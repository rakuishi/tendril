import Foundation
import Testing
@testable import TendrilCore

@Suite struct GitWritingTests {
    let client = GitClient()

    /// コミットの作者を、確認用のリポジトリの中だけで設定する
    private func sandbox() throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks", "core.autocrlf": "false"] { try s.git("config", key, value) }
        return s
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func files(_ s: Sandbox) async throws -> [WorkingFile] { try await client.status(in: s.repo).files }
    private func file(_ s: Sandbox, _ path: String) async throws -> WorkingFile {
        try #require(try await files(s).first { $0.path == path })
    }
    /// 前後の空白も含めて、git の出力をそのまま比べる
    private func snapshot(_ s: Sandbox) throws -> String {
        try s.git("status", "--porcelain=v2", "--branch", "--untracked-files=all") + "\n" + s.git("ls-files", "--stage")
            + "\n" + s.git("diff") + "\n" + s.git("log", "-1", "--format=%H%B")
    }
    private func index(_ s: Sandbox, _ path: String) async throws -> String {
        String(decoding: try await client.runner.run(["cat-file", "blob", ":" + path], in: s.repo), as: UTF8.self)
    }
    private func lines(_ change: FileChange, _ s: Sandbox) async throws -> [DiffLine] {
        guard case .text(let lines) = try await client.diff(of: change, in: s.repo) else { return [] }
        return lines.filter { $0.kind == .added || $0.kind == .removed }
    }

    // MARK: 取り消し

    @Test func undoRestoresPartiallyStagedState() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "2\n"); try s.git("add", "a.txt"); try s.write("a.txt", "3\n")
        let before = try snapshot(s)
        let entry = try #require(try await client.stage(files(s), in: s.repo))
        #expect(try await index(s, "a.txt") == "3\n")
        let after = try snapshot(s)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try snapshot(s) == after)
        // 何も変わらない操作は記録しない
        #expect(try await client.stage([], in: s.repo) == nil)
    }

    @Test func undoStopsWhenChangedOutside() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "2\n")
        let entry = try #require(try await client.stage(files(s), in: s.repo))
        try s.write("b.txt", "b\n"); try s.git("add", "b.txt")
        let changed = try snapshot(s)
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try snapshot(s) == changed)
        try s.git("rm", "-q", "--cached", "b.txt")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try await client.status(in: s.repo).staged.isEmpty)
        // 別のブランチに移っていたら戻さない
        let again = try #require(try await client.stage([file(s, "a.txt")], in: s.repo))
        try s.git("switch", "-q", "-c", "other")
        await #expect(throws: OperationError.self) { try await client.apply(again, .undo, in: s.repo) }
    }

    // MARK: コミット

    @Test func firstCommitAndUndo() async throws {
        let s = try sandbox()
        try s.write("a.txt", "a\n"); try s.git("add", "a.txt"); try s.write("b.txt", "b\n")
        let message = "最初のコミット\n\n# 見出しも残る\n本文"
        let entry = try #require(try await client.commit(message: message, in: s.repo))
        #expect(try await client.headMessage(in: s.repo) == message)
        #expect(entry.movesHead && entry.message == message)
        try await client.apply(entry, .undo, in: s.repo)
        var status = try await client.status(in: s.repo)
        #expect(status.head == nil && status.branch == "main")
        #expect(status.staged.map(\.path) == ["a.txt"] && status.unstaged.map(\.path) == ["b.txt"])
        try await client.apply(entry, .redo, in: s.repo)
        status = try await client.status(in: s.repo)
        #expect(status.head != nil && status.staged.isEmpty)
        #expect(try await client.headMessage(in: s.repo) == message)
    }

    @Test func amendAndUndo() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "2\n"); try s.git("add", "a.txt")
        let before = try snapshot(s)
        let entry = try #require(try await client.commit(message: "amended", amend: true, in: s.repo))
        #expect(try s.git("log", "--format=%s") == "amended")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
    }

    @Test func pushedCommitIsDetected() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.git("clone", "-q", "--bare", s.repo, s.root + "/remote.git")
        try s.git("remote", "add", "origin", s.root + "/remote.git")
        try s.write("a.txt", "2\n"); try s.git("add", "a.txt")
        let entry = try #require(try await client.commit(message: "second", in: s.repo))
        try s.git("fetch", "-q")
        let first = try s.git("rev-parse", "HEAD~1")
        #expect(await client.isPushed(first, in: s.repo))
        #expect(await client.removesPushedCommit(entry, .undo, in: s.repo) == false)
        try s.git("push", "-q", "origin", "main")
        #expect(await client.removesPushedCommit(entry, .undo, in: s.repo))
        // やり直しは先へ進むだけなので、警告しない
        #expect(await client.removesPushedCommit(entry, .redo, in: s.repo) == false)
    }

    @Test func failedHookKeepsEverything() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "2\n"); try s.git("add", "a.txt")
        let hook = s.repo + "/.git/hooks/pre-commit"
        try FileManager.default.createDirectory(atPath: s.repo + "/.git/hooks", withIntermediateDirectories: true)
        try "#!/bin/sh\necho 'lint failed' >&2\nexit 1\n".write(toFile: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook)
        let before = try snapshot(s)
        let error = await #expect(throws: GitError.self) { try await client.commit(message: "x", in: s.repo) }
        #expect(error?.stderr.contains("lint failed") == true)
        #expect(try snapshot(s) == before)
    }

    @Test func mergeCommitIsNotRecorded() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.git("switch", "-q", "-c", "side"); try s.write("b.txt", "b\n"); try s.commit("side")
        try s.git("switch", "-q", "main"); try s.write("c.txt", "c\n"); try s.commit("main")
        try s.git("merge", "-q", "--no-commit", "side")
        #expect(try await client.commit(message: "merge", in: s.repo) == nil)
        #expect(try s.git("log", "-1", "--format=%P").split(separator: " ").count == 2)
    }

    // MARK: 破棄

    @Test func discardEveryKindAndUndo() async throws {
        let s = try sandbox()
        try s.write("mod.txt", "1\n"); try s.write("both.txt", "1\n"); try s.write("gone.txt", "g\n")
        try s.write("old.txt", "1\n2\n3\n4\n"); try s.write("run.sh", "#!/bin/sh\n"); try s.commit("first")
        let clean = try s.git("rev-parse", "HEAD^{tree}")
        try s.write("mod.txt", "2\n")
        try s.write("both.txt", "2\n"); try s.git("add", "both.txt"); try s.write("both.txt", "3\n")
        try FileManager.default.removeItem(atPath: s.repo + "/gone.txt")
        try s.git("mv", "old.txt", "new.txt"); try s.write("new.txt", "1\n2\n3\n4\n5\n")
        try s.write("added.txt", "a\n"); try s.git("add", "added.txt")
        try s.write("dir/deep/*.txt", "未追跡\n")
        try FileManager.default.createSymbolicLink(atPath: s.repo + "/link", withDestinationPath: "/nonexistent")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo + "/run.sh")
        let before = try snapshot(s)

        let entry = try #require(try await client.discard(files(s), in: s.repo))
        #expect(try await files(s).isEmpty)
        #expect(try s.git("write-tree") == clean)
        #expect(read(s, "old.txt") == "1\n2\n3\n4\n" && read(s, "new.txt") == nil && read(s, "both.txt") == "1\n")
        #expect(!FileManager.default.fileExists(atPath: s.repo + "/dir"))

        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
        #expect(read(s, "dir/deep/*.txt") == "未追跡\n" && read(s, "both.txt") == "3\n")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: s.repo + "/link") == "/nonexistent")
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try await files(s).isEmpty)
    }

    @Test func discardTouchesOnlyChosenFiles() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.write("old.txt", "1\n2\n3\n"); try s.commit("first")
        try s.write("a.txt", "2\n"); try s.write("*.txt", "star\n"); try s.write("other.txt", "o\n")
        // "*.txt" という名前のファイルだけが消える
        _ = try await client.discard([file(s, "*.txt")], in: s.repo)
        #expect(read(s, "*.txt") == nil && read(s, "a.txt") == "2\n" && read(s, "other.txt") == "o\n")
        // 名前を変えたあと、元の名前で作り直したファイルには触らない
        try s.git("mv", "old.txt", "new.txt"); try s.write("old.txt", "作り直した\n")
        _ = try await client.discard([file(s, "new.txt")], in: s.repo)
        #expect(read(s, "new.txt") == nil && read(s, "old.txt") == "作り直した\n")
    }

    @Test func discardBeforeFirstCommit() async throws {
        let s = try sandbox()
        try s.write("a.txt", "a\n"); try s.git("add", "a.txt")
        let entry = try #require(try await client.discard(files(s), in: s.repo))
        #expect(read(s, "a.txt") == nil)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(read(s, "a.txt") == "a\n")
        #expect(try await client.status(in: s.repo).staged.map(\.path) == ["a.txt"])
    }

    /// 消したファイルと同じ名前のフォルダができていたら、フォルダの中身を守る
    @Test func discardRefusesToReplaceFolder() async throws {
        let s = try sandbox()
        try s.write("a", "1\n"); try s.write("d/x", "x\n"); try s.commit("first")
        try FileManager.default.removeItem(atPath: s.repo + "/a"); try s.write("a/inner.txt", "大事\n")
        try FileManager.default.removeItem(atPath: s.repo + "/d"); try s.write("d", "ファイル\n")
        await #expect(throws: OperationError.self) { try await client.discard([file(s, "a")], in: s.repo) }
        await #expect(throws: OperationError.self) { try await client.discard([file(s, "d/x")], in: s.repo) }
        #expect(read(s, "a/inner.txt") == "大事\n" && read(s, "d") == "ファイル\n")
    }

    @Test func undoDiscardStopsWhenFileWasEdited() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "2\n")
        let entry = try #require(try await client.discard(files(s), in: s.repo))
        try s.write("a.txt", "新しい編集\n")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(read(s, "a.txt") == "新しい編集\n")
    }

    // MARK: 行単位

    @Test func stageUnstageAndDiscardLines() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n2\n3\n4\n5\n"); try s.commit("first")
        try s.write("a.txt", "1\nTWO\n3\n4\n5\n6\tタブ\r\n")
        var change = try #require(try await file(s, "a.txt").unstaged)
        var all = try await lines(change, s)
        #expect(all.count == 3)

        // 追加された最後の行だけ。タブや CR もそのまま入る
        let entry = try #require(try await client.apply(.stage, lines: [all[2]], of: change, in: s.repo))
        #expect(try await index(s, "a.txt") == "1\n2\n3\n4\n5\n6\tタブ\r\n")
        #expect(read(s, "a.txt") == "1\nTWO\n3\n4\n5\n6\tタブ\r\n")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try await client.status(in: s.repo).staged.isEmpty)

        // 削除された行だけ
        _ = try await client.apply(.stage, lines: [all[0]], of: change, in: s.repo)
        #expect(try await index(s, "a.txt") == "1\n3\n4\n5\n")

        // すべてステージしてから、1 行だけ解除する
        _ = try await client.stage([file(s, "a.txt")], in: s.repo)
        change = try #require(try await file(s, "a.txt").staged)
        all = try await lines(change, s)
        _ = try await client.apply(.unstage, lines: [all[2]], of: change, in: s.repo)
        #expect(try await index(s, "a.txt") == "1\nTWO\n3\n4\n5\n")

        // 残った未ステージの行を破棄し、取り消す
        change = try #require(try await file(s, "a.txt").unstaged)
        let discard = try #require(try await client.apply(.discard, lines: lines(change, s), of: change, in: s.repo))
        #expect(read(s, "a.txt") == "1\nTWO\n3\n4\n5\n")
        try await client.apply(discard, .undo, in: s.repo)
        #expect(read(s, "a.txt") == "1\nTWO\n3\n4\n5\n6\tタブ\r\n")
    }

    @Test func linesWithoutFinalNewline() async throws {
        let s = try sandbox()
        try s.write("a.txt", "a"); try s.commit("first")
        try s.write("a.txt", "a\nb\nc")
        let change = try #require(try await file(s, "a.txt").unstaged)
        let b = try #require(try await lines(change, s).first { $0.text == "b" })
        // 元の "a" には改行が無いが、後ろに行が付くので補う
        _ = try await client.apply(.stage, lines: [b], of: change, in: s.repo)
        #expect(try await index(s, "a.txt") == "a\nb\n")
    }

    @Test func partialDiscardKeepsModeAndLineEndings() async throws {
        let s = try sandbox()
        try s.git("config", "core.autocrlf", "true")
        try s.write("a.sh", "1\r\n2\r\n"); try s.commit("first")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo + "/a.sh")
        try s.git("add", "a.sh"); try s.git("commit", "-q", "-m", "mode")
        try s.write("a.sh", "1\r\n2\r\n3\r\n4\r\n")
        let change = try #require(try await file(s, "a.sh").unstaged)
        let three = try #require(try await lines(change, s).first { $0.text == "3" })
        _ = try await client.apply(.discard, lines: [three], of: change, in: s.repo)
        #expect(read(s, "a.sh") == "1\r\n2\r\n4\r\n")
        #expect(FileManager.default.isExecutableFile(atPath: s.repo + "/a.sh"))
    }

    @Test func linesOfAddedDeletedAndRenamedFiles() async throws {
        let s = try sandbox()
        try s.write("gone.txt", "1\n2\n"); try s.write("old.txt", "1\n2\n3\n4\n5\n"); try s.commit("first")
        try s.write("new.txt", "a\nb\n"); try s.git("add", "new.txt")
        try s.git("rm", "-q", "gone.txt")
        try s.git("mv", "old.txt", "moved.txt"); try s.write("moved.txt", "1\n2\n3\n4\n5\n6\n"); try s.git("add", "-A")

        let added = try #require(try await file(s, "new.txt").staged)
        _ = try await client.apply(.unstage, lines: [lines(added, s)[0]], of: added, in: s.repo)
        #expect(try await index(s, "new.txt") == "b\n")

        let gone = try #require(try await file(s, "gone.txt").staged)
        _ = try await client.apply(.unstage, lines: [lines(gone, s)[1]], of: gone, in: s.repo)
        #expect(try await index(s, "gone.txt") == "2\n")

        // 名前の変更は残し、中身の変更だけを解除する
        let moved = try #require(try await file(s, "moved.txt").staged)
        #expect(moved.kind == .renamed)
        _ = try await client.apply(.unstage, lines: lines(moved, s), of: moved, in: s.repo)
        #expect(try await index(s, "moved.txt") == "1\n2\n3\n4\n5\n")
        #expect(try await file(s, "moved.txt").staged?.kind == .renamed)
    }

    @Test func staleLinesAreRefused() async throws {
        let s = try sandbox()
        try s.write("a.txt", "1\n"); try s.commit("first")
        try s.write("a.txt", "1\n2\n")
        let change = try #require(try await file(s, "a.txt").unstaged)
        let shown = try await lines(change, s)
        try s.write("a.txt", "1\n別の内容\n")
        await #expect(throws: OperationError.self) { try await client.apply(.discard, lines: shown, of: change, in: s.repo) }
        #expect(read(s, "a.txt") == "1\n別の内容\n")
    }
}
