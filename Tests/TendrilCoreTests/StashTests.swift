import Foundation
import Testing
@testable import TendrilCore

@Suite struct StashTests {
    let client = GitClient()

    private func sandbox() throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks", "core.autocrlf": "false"] { try s.git("config", key, value) }
        try s.write("a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n"); try s.write("b.txt", "1\n"); try s.write("gone.txt", "g\n")
        try s.write("old.txt", "x\ny\nz\n"); try s.commit("first")
        return s
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func snapshot(_ s: Sandbox) throws -> String {
        try s.git("status", "--porcelain=v2", "--branch", "--untracked-files=all") + "\n" + s.git("ls-files", "--stage")
            + "\n" + s.git("diff") + "\n" + s.git("log", "-1", "--format=%H%B")
    }
    private func stashes(_ s: Sandbox) async throws -> [Stash] { try await client.stashes(in: s.repo) }

    /// ステージ済み・一部だけステージ・削除・名前の変更・新しいファイルを混ぜる
    private func makeChanges(_ s: Sandbox) throws {
        try s.write("a.txt", "one\n2\n3\n4\n5\n6\n7\n8\n9\n"); try s.git("add", "a.txt")
        try s.write("a.txt", "one\n2\n3\n4\n5\n6\n7\n8\nnine\n")
        try FileManager.default.removeItem(atPath: s.repo + "/gone.txt")
        try s.git("mv", "old.txt", "new.txt")
        try s.write("dir/*.txt", "未追跡\n")
    }

    @Test func pushAndApplyWithUndoAndRedo() async throws {
        let s = try sandbox()
        let clean = try snapshot(s)
        try makeChanges(s)
        let dirty = try snapshot(s)

        let push = try #require(try await client.stashChanges(message: " 作業中 ", in: s.repo))
        #expect(try snapshot(s) == clean)
        #expect(read(s, "dir/*.txt") == nil)
        #expect(try await stashes(s).map(\.message) == ["On main: 作業中"])
        let stash = try #require(try await stashes(s).first)
        try await client.apply(push, .undo, in: s.repo)
        #expect(try snapshot(s) == dirty)
        #expect(try await stashes(s).isEmpty)
        try await client.apply(push, .redo, in: s.repo)
        #expect(try snapshot(s) == clean)
        #expect(try await stashes(s).map(\.sha) == [stash.sha])
        #expect(try await stashes(s).map(\.message) == ["On main: 作業中"])

        // 一部だけのステージも元どおりになる
        let apply = try #require(try await client.applyStash(stash, in: s.repo))
        #expect(try snapshot(s) == dirty)
        #expect(try await stashes(s).map(\.sha) == [stash.sha])
        try await client.apply(apply, .undo, in: s.repo)
        #expect(try snapshot(s) == clean)
        #expect(read(s, "dir/*.txt") == nil)
        #expect(try await stashes(s).map(\.sha) == [stash.sha])
        try await client.apply(apply, .redo, in: s.repo)
        #expect(try snapshot(s) == dirty)
        #expect(try await stashes(s).map(\.sha) == [stash.sha])
    }

    @Test func applyKeepsStashAndOtherChanges() async throws {
        let s = try sandbox()
        try s.write("a.txt", "stashed\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        let stash = try #require(try await stashes(s).first)
        #expect(stash.message.hasPrefix("WIP on main:"))
        try s.write("b.txt", "2\n"); try s.git("add", "b.txt"); try s.write("b.txt", "3\n")
        let before = try snapshot(s)
        let entry = try #require(try await client.applyStash(stash, in: s.repo))
        #expect(read(s, "a.txt") == "stashed\n" && read(s, "b.txt") == "3\n")
        #expect(try await client.status(in: s.repo).staged.map(\.path) == ["b.txt"])
        #expect(try await stashes(s).count == 1)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
        #expect(try await stashes(s).count == 1)
    }

    /// スタッシュのあとで名前を変えたファイルにも、取り消しが効く
    @Test func applyIntoRenamedFile() async throws {
        let s = try sandbox()
        try s.write("a.txt", "one\n2\n3\n4\n5\n6\n7\n8\n9\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        try s.git("mv", "a.txt", "moved.txt"); try s.commit("rename")
        let before = try snapshot(s)
        let entry = try #require(try await client.applyStash(stashes(s)[0], in: s.repo))
        #expect(read(s, "moved.txt")?.hasPrefix("one\n") == true && read(s, "a.txt") == nil)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
        #expect(read(s, "moved.txt")?.hasPrefix("1\n") == true)
    }

    /// ステージだけが合わないときは、変更だけを戻す
    @Test func fallsBackWhenStagedPartDoesNotFit() async throws {
        let s = try sandbox()
        try s.write("b.txt", "2\n"); try s.git("add", "b.txt"); try s.write("b.txt", "final\n")
        try s.write("new.txt", "stashed\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        try s.write("b.txt", "final\n"); try s.commit("same result")
        #expect(try await client.applyStash(stashes(s)[0], in: s.repo) != nil)
        #expect(read(s, "b.txt") == "final\n" && read(s, "new.txt") == "stashed\n")
    }

    @Test func failedApplyChangesNothing() async throws {
        let s = try sandbox()
        try s.write("a.txt", "one\n2\n3\n4\n5\n6\n7\n8\n9\n"); try s.write("b.txt", "mine\n"); try s.write("new.txt", "stashed\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        let stash = try #require(try await stashes(s).first)
        func expectRefused() async throws -> (any Error)? {
            let before = try snapshot(s)
            let error = await #expect(throws: (any Error).self) { try await client.applyStash(stash, in: s.repo) }
            #expect(try snapshot(s) == before)
            #expect(try await stashes(s).map(\.sha) == [stash.sha])
            return error
        }
        // 新しいファイルと同じ名前のファイルがある
        try s.write("new.txt", "other\n")
        _ = try await expectRefused()
        #expect(read(s, "new.txt") == "other\n" && read(s, "a.txt")?.hasPrefix("1\n") == true)
        try FileManager.default.removeItem(atPath: s.repo + "/new.txt")
        // 編集中のファイルを上書きする
        try s.write("a.txt", "editing\n")
        _ = try await expectRefused()
        #expect(read(s, "a.txt") == "editing\n")
        // 競合する
        try s.write("a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n"); try s.write("b.txt", "theirs\n"); try s.commit("theirs")
        let error = try await expectRefused()
        #expect(error?.localizedDescription.contains("b.txt") == true)
        #expect(read(s, "b.txt") == "theirs\n" && read(s, "new.txt") == nil)
    }

    @Test func dropAndUndo() async throws {
        let s = try sandbox()
        for name in ["one", "two", "three"] {
            try s.write("b.txt", name + "\n")
            _ = try await client.stashChanges(message: name, in: s.repo)
        }
        let two = try #require(try await stashes(s).first { $0.message == "On main: two" })
        let entry = try #require(try await client.dropStash(two, in: s.repo))
        #expect(try await stashes(s).map(\.message) == ["On main: three", "On main: one"])
        // スタッシュだけの操作は、作業ツリーを編集したあとでも戻せて、編集に触らない
        try s.write("b.txt", "editing\n"); try s.git("add", "b.txt")
        let edited = try snapshot(s)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try await stashes(s).map(\.message) == ["On main: two", "On main: three", "On main: one"])
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try await stashes(s).map(\.message) == ["On main: three", "On main: one"])
        #expect(try snapshot(s) == edited)
        await #expect(throws: OperationError.self) { try await client.dropStash(two, in: s.repo) }
    }

    /// 最後のスタッシュが消える瞬間に一覧を読んでも、失敗しない
    @Test func listingWhileDropping() async throws {
        let s = try sandbox()
        try s.write("b.txt", "2\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        let stash = try await stashes(s)[0]
        let client = client, repo = s.repo
        for _ in 0..<15 {
            async let dropped: Void = client.dropStash(sha: stash.sha, in: repo)
            for _ in 0..<4 { _ = try await client.stashes(in: repo) }
            try await dropped
            #expect(try await stashes(s).isEmpty)
            try await client.storeStash(stash, in: s.repo)
        }
    }

    @Test func undoStopsWhenChangedOutside() async throws {
        let s = try sandbox()
        try s.write("b.txt", "2\n")
        let push = try #require(try await client.stashChanges(message: "", in: s.repo))
        // 同じファイルを編集した
        try s.write("b.txt", "editing\n")
        await #expect(throws: OperationError.self) { try await client.apply(push, .undo, in: s.repo) }
        #expect(read(s, "b.txt") == "editing\n")
        #expect(try await stashes(s).count == 1)
        // スタッシュが外で消された
        try s.write("b.txt", "1\n"); try s.git("stash", "drop")
        await #expect(throws: OperationError.self) { try await client.apply(push, .undo, in: s.repo) }
        #expect(read(s, "b.txt") == "1\n")
    }

    @Test func refusesWhenNothingToStashOrMerging() async throws {
        let s = try sandbox()
        await #expect(throws: OperationError.self) { try await client.stashChanges(message: "", in: s.repo) }
        try s.git("switch", "-q", "-c", "side"); try s.write("side.txt", "s\n"); try s.commit("side")
        try s.git("switch", "-q", "main"); try s.git("merge", "-q", "--no-ff", "--no-commit", "side")
        let before = try snapshot(s)
        await #expect(throws: OperationError.self) { try await client.stashChanges(message: "", in: s.repo) }
        #expect(try snapshot(s) == before)
    }

    /// 中にある別のリポジトリには触らない
    @Test func leavesNestedRepositoryAlone() async throws {
        let s = try sandbox()
        try s.write("sub/inner.txt", "i\n")
        try s.git("init", "-q", at: s.repo + "/sub"); try s.git("add", "-A", at: s.repo + "/sub")
        try s.git("commit", "-q", "-m", "inner", at: s.repo + "/sub")
        try s.write("b.txt", "2\n")
        let entry = try #require(try await client.stashChanges(message: "", in: s.repo))
        #expect(read(s, "b.txt") == "1\n" && read(s, "sub/inner.txt") == "i\n")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(read(s, "b.txt") == "2\n" && read(s, "sub/inner.txt") == "i\n")
    }

    /// スタッシュは全 Worktree で共有なので、別の場所にも戻せる
    @Test func applyInAnotherWorktree() async throws {
        let s = try sandbox()
        try s.write("b.txt", "2\n")
        _ = try await client.stashChanges(message: "", in: s.repo)
        let other = s.root + "/other"
        try s.git("worktree", "add", "-q", "-b", "other", other)
        let entry = try #require(try await client.applyStash(stashes(s)[0], in: other))
        #expect(FileManager.default.contents(atPath: other + "/b.txt") == Data("2\n".utf8) && read(s, "b.txt") == "1\n")
        try await client.apply(entry, .undo, in: other)
        #expect(FileManager.default.contents(atPath: other + "/b.txt") == Data("1\n".utf8))
        #expect(try await stashes(s).count == 1)
    }
}
