import Foundation
import Testing
@testable import TendrilCore

/// 一時フォルダに本物のリポジトリを作って確かめる
final class Sandbox {
    let root: String
    var repo: String { root + "/repo" }

    init() throws {
        let base = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("tendril-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base.appendingPathComponent("repo"), withIntermediateDirectories: true)
        root = String(cString: realpath(base.path, nil))
        try git("init", "-q", "-b", "main")
    }
    deinit { try? FileManager.default.removeItem(atPath: root) }

    @discardableResult
    func git(_ args: String..., at dir: String? = nil) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                       "-c", "core.hooksPath=/dev/null", "-c", "protocol.file.allow=always"] + args
        p.currentDirectoryURL = URL(fileURLWithPath: dir ?? repo)
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func write(_ path: String, _ text: String) throws {
        let url = URL(fileURLWithPath: repo + "/" + path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func commit(_ message: String) throws {
        try git("add", "-A")
        try git("commit", "-q", "-m", message)
    }
}

private func texts(_ diff: FileDiff, _ kind: DiffLine.Kind) -> [String] {
    guard case .text(let lines) = diff else { return [] }
    return lines.filter { $0.kind == kind }.map(\.text)
}

@Suite struct GitReadingTests {
    let client = GitClient()

    @Test func worktreeAppearsOnceUnderItsRepository() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.commit("first")
        try s.git("worktree", "add", "-q", "-b", "feat/x", s.root + "/repo.worktrees/feat-x")
        let result = await RepositoryScanner(client: client).scan(root: s.root)
        #expect(result.failures.isEmpty)
        #expect(result.repositories.count == 1)
        #expect(result.repositories.first?.path == s.repo)
        #expect(result.repositories.first?.worktrees.map(\.branch) == ["main", "feat/x"])
        #expect(result.repositories.first?.worktrees.map(\.isMain) == [true, false])

        try FileManager.default.removeItem(atPath: s.root + "/repo.worktrees/feat-x")
        let again = try await client.repository(at: s.repo)
        #expect(again?.worktrees.last?.isMissing == true)
    }

    @Test func scansOnlyDirectlyUnderTheRoot() async throws {
        let s = try Sandbox()
        try s.git("init", "-q", s.root + "/group/nested")
        try FileManager.default.createSymbolicLink(atPath: s.root + "/link", withDestinationPath: s.repo)
        #expect(RepositoryScanner.candidates(under: s.root) == [s.repo])
        #expect(RepositoryScanner.candidates(under: s.repo) == [s.repo])
        #expect(RepositoryScanner.candidates(under: s.root + "/missing").isEmpty)
    }

    @Test func statusWithOddNames() async throws {
        let s = try Sandbox()
        try s.write("old name.txt", "1\n2\n3\n4\n5\n"); try s.write("both.txt", "x\n"); try s.commit("first")
        try s.git("mv", "old name.txt", "新しい 名前.txt")
        try s.write("both.txt", "y\n"); try s.git("add", "both.txt"); try s.write("both.txt", "z\n")
        try s.write("dir/*.txt", "star\n")
        let status = try await client.status(in: s.repo)
        #expect(status.branch == "main")
        let renamed = try #require(status.staged.first { $0.kind == .renamed })
        #expect(renamed.path == "新しい 名前.txt" && renamed.oldPath == "old name.txt")
        #expect(status.unstaged.contains { $0.path == "dir/*.txt" && $0.kind == .untracked })
        #expect(status.changedFileCount == 3)

        let staged = try #require(status.staged.first { $0.path == "both.txt" })
        let unstaged = try #require(status.unstaged.first { $0.path == "both.txt" })
        #expect(texts(try await client.diff(of: staged, in: s.repo), .added) == ["y"])
        #expect(texts(try await client.diff(of: unstaged, in: s.repo), .added) == ["z"])
        #expect(texts(try await client.diff(of: unstaged, in: s.repo), .removed) == ["y"])
    }

    @Test func stageAndUnstage() async throws {
        let s = try Sandbox()
        // 最初のコミットの前でも、ステージと取り消しができる
        try s.write("first.txt", "1\n")
        _ = try await client.stage(try await client.status(in: s.repo).files, in: s.repo)
        #expect(try await client.status(in: s.repo).staged.count == 1)
        try s.write("first.txt", "2\n")
        _ = try await client.unstage(try await client.status(in: s.repo).files, in: s.repo)
        #expect(try await client.status(in: s.repo).staged.isEmpty)
        try s.write("a.txt", "a\n"); try s.write("gone.txt", "g\n"); try s.write("old.txt", "1\n2\n3\n4\n"); try s.commit("first")

        try s.write("a.txt", "b\n"); try s.write("*.txt", "star\n"); try s.write("-dash 日本.txt", "d\n")
        try FileManager.default.removeItem(atPath: s.repo + "/gone.txt")
        var files = try await client.status(in: s.repo).files
        #expect(files.map(\.path) == ["*.txt", "-dash 日本.txt", "a.txt", "gone.txt"])
        // "*.txt" という名前のファイルだけが対象になる
        _ = try await client.stage([files[0]], in: s.repo)
        #expect(try await client.status(in: s.repo).staged.map(\.path) == ["*.txt"])
        // 空の指定で全ファイルを巻き込まない
        _ = try await client.unstage([], in: s.repo)
        #expect(try await client.status(in: s.repo).staged.count == 1)
        _ = try await client.stage(files, in: s.repo)
        #expect(try await client.status(in: s.repo).unstaged.isEmpty)

        // 一部だけステージした状態でも、1 行にまとまる
        try s.write("a.txt", "c\n")
        files = try await client.status(in: s.repo).files
        let a = try #require(files.first { $0.path == "a.txt" })
        #expect(files.count == 4 && a.changes.count == 2)
        _ = try await client.unstage(files, in: s.repo)
        #expect(try await client.status(in: s.repo).staged.isEmpty)
        #expect(try String(contentsOfFile: s.repo + "/a.txt", encoding: .utf8) == "c\n")  // 内容は変わらない

        // 名前の変更は、元のファイルごと取り消す
        try s.git("mv", "old.txt", "new.txt")
        let renamed = try #require(try await client.status(in: s.repo).files.first { $0.path == "new.txt" })
        #expect(renamed.change.kind == .renamed)
        _ = try await client.unstage([renamed], in: s.repo)
        #expect(try await client.status(in: s.repo).staged.isEmpty)
    }

    /// ステージ済みの名前変更・削除のあとに、同じファイルをさらに変えた場合
    @Test func stageAfterStagedRename() async throws {
        let s = try Sandbox()
        try s.write("old.txt", "1\n2\n3\n4\n"); try s.write("gone.txt", "g\n"); try s.commit("first")
        try s.git("mv", "old.txt", "new.txt")
        try s.git("rm", "-q", "gone.txt")
        try s.write("new.txt", "1\n2\n3\n4\n5\n")
        let files = try await client.status(in: s.repo).files
        let renamed = try #require(files.first { $0.path == "new.txt" })
        #expect(renamed.change.kind == .renamed && renamed.changes.count == 2)

        // 元のパスはもう無いが、ステージできる。ステージ済みのファイルが混ざっていてもよい
        _ = try await client.stage(files, in: s.repo)
        var status = try await client.status(in: s.repo)
        #expect(status.unstaged.isEmpty && status.staged.count == 2)

        // 取り消しは、元のパスごと戻す
        _ = try await client.unstage(status.files, in: s.repo)
        status = try await client.status(in: s.repo)
        #expect(status.staged.isEmpty)
        #expect(Set(status.unstaged.map(\.path)) == ["old.txt", "new.txt", "gone.txt"])
    }

    @Test func emptyRepository() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.git("add", "a.txt")
        let status = try await client.status(in: s.repo)
        #expect(status.head == nil && status.branch == "main")
        #expect(texts(try await client.diff(of: status.staged[0], in: s.repo), .added) == ["a"])
        #expect(try await client.refs(in: s.repo).locals.isEmpty)
    }

    @Test func refsTrackUpstreamAndWorktrees() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.commit("first")
        try s.git("clone", "-q", s.repo, s.root + "/clone")
        let clone = s.root + "/clone"
        try s.git("commit", "-q", "--allow-empty", "-m", "ahead", at: clone)
        try s.git("tag", "-a", "v1", "-m", "tag", at: clone)
        try s.git("worktree", "add", "-q", "-b", "other", s.root + "/wt", at: clone)
        let refs = try await client.refs(in: clone)
        let main = try #require(refs.locals.first { $0.name == "main" })
        #expect(main.isHead && main.ahead == 1 && main.behind == 0 && main.upstream == "origin/main")
        #expect(refs.locals.first { $0.name == "other" }?.worktreePath == s.root + "/wt")
        #expect(refs.remotes.map(\.name) == ["origin/main"])  // origin/HEAD は出さない
        #expect(refs.labels[main.sha]?.contains(RefLabel(name: "v1", kind: .tag)) == true)
    }

    @Test func tagsAreNewestFirst() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.commit("first")
        let first = try s.git("rev-parse", "HEAD").trimmingCharacters(in: .whitespacesAndNewlines)
        for name in ["v1.9", "v1.10", "release/x"] { try s.git("tag", name) }
        try s.git("tag", "a-file", "HEAD:a.txt")  // コミットを指さないタグ
        try s.write("a.txt", "b\n"); try s.commit("second")
        try s.git("-c", "user.name=T", "-c", "user.email=t@example.com", "tag", "-a", "v2", "-m", "二つ目\n\n本文", first)
        let refs = try await client.refs(in: s.repo)
        #expect(refs.tags.map(\.name) == ["v2", "v1.10", "v1.9", "release/x"])
        let annotated = try #require(refs.tags.first { $0.name == "v2" })
        #expect(annotated.sha == first && annotated.message == "二つ目")
        #expect(refs.tags.first { $0.name == "v1.9" }?.message == nil)
        #expect(refs.sha(of: "refs/tags/v2") == first)
        #expect(refs.sha(of: "refs/tags/gone") == nil)
        #expect(try await client.log(.ref("refs/tags/v2"), limit: 10, in: s.repo).map(\.subject) == ["first"])
    }

    @Test func logAndCommitDiff() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "one\r\n-- dash\r\n"); try s.commit("first\n\nbody text")
        try s.write("a.txt", "one\r\n"); try s.commit("日本語の件名")
        let commits = try await client.log(.ref("refs/heads/main"), limit: 10, in: s.repo)
        #expect(commits.map(\.subject) == ["日本語の件名", "first"])
        #expect(commits[1].body == "body text")
        let files = try await client.files(of: commits[0], in: s.repo)
        // "--- dash" という行を、ファイル名の見出しと取り違えない
        #expect(texts(try await client.diff(of: files[0], in: s.repo), .removed) == ["-- dash"])
        let first = try await client.files(of: commits[1], in: s.repo)
        #expect(first.map(\.kind) == [.added])
        #expect(texts(try await client.diff(of: first[0], in: s.repo), .added) == ["one", "-- dash"])
        #expect(try await client.log(.ref("HEAD"), limit: 1, in: s.repo).count == 1)
    }

    @Test func stashIncludesUntracked() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.commit("first")
        try s.write("a.txt", "b\n"); try s.write("new.txt", "new\n")
        try s.git("stash", "push", "-q", "-u", "-m", "wip")
        let stashes = try await client.stashes(in: s.repo)
        #expect(stashes.count == 1 && stashes[0].message.contains("wip"))
        let log = try await client.log(.stash(stashes[0].sha), limit: 10, in: s.repo)
        #expect(log.count == 2)
        let files = try await client.files(of: log[0], isStash: true, in: s.repo)
        #expect(files.map(\.path) == ["a.txt", "new.txt"])
        #expect(texts(try await client.diff(of: files[1], in: s.repo), .added) == ["new"])
        let details = try await client.details(of: log[0], isStash: true, in: s.repo)
        #expect(details.map { texts($0.diff, .added) } == [["b"], ["new"]])
    }

    @Test func detailsCoverAllFiles() async throws {
        let s = try Sandbox()
        try s.write("a b.txt", "1\n"); try s.write("old.txt", "1\n2\n3\n4\n5\n"); try s.write("gone.txt", "x\n")
        try s.write("q\"uote.txt", "1\n"); try s.commit("first")
        // 本文に、見出しとそっくりな行を入れる
        try s.write("a b.txt", "1\ndiff --git a/x b/x\nrename to y\n")
        try s.git("mv", "old.txt", "新しい.txt"); try s.write("新しい.txt", "1\n2\n3\n4\nfive\n")
        try s.git("rm", "-q", "gone.txt"); try s.write("q\"uote.txt", "2\n"); try s.write("bin.dat", "a\0b")
        try s.write("big.txt", String(repeating: "x\n", count: GitClient.maxFileLines + 1))
        try s.commit("second")
        let commit = try await client.log(.ref("HEAD"), limit: 1, in: s.repo)[0]
        let entries = try await client.details(of: commit, in: s.repo)
        #expect(entries.map(\.file) == (try await client.files(of: commit, in: s.repo)))
        let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.file.path, $0) })
        #expect(texts(byPath["a b.txt"]!.diff, .added) == ["diff --git a/x b/x", "rename to y"])
        #expect(byPath["a b.txt"]!.added == 2 && byPath["a b.txt"]!.removed == 0)
        #expect(texts(byPath["新しい.txt"]!.diff, .added) == ["five"])
        #expect(byPath["新しい.txt"]!.removed == 1)
        #expect(texts(byPath["gone.txt"]!.diff, .removed) == ["x"])
        #expect(texts(byPath["q\"uote.txt"]!.diff, .added) == ["2"])
        #expect(byPath["bin.dat"]!.diff == .message("Binary file") && byPath["bin.dat"]!.added == nil)
        #expect(byPath["big.txt"]!.added == GitClient.maxFileLines + 1)
        if case .text = byPath["big.txt"]!.diff { Issue.record("大きいファイルは省略する") }
    }

    @Test func conflictShowsDiff() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "base\n"); try s.commit("first")
        try s.git("checkout", "-q", "-b", "side"); try s.write("a.txt", "side\n"); try s.commit("side")
        try s.git("checkout", "-q", "main"); try s.write("a.txt", "main\n"); try s.commit("main")
        try s.git("merge", "side")
        let status = try await client.status(in: s.repo)
        #expect(status.unstaged.map(\.kind) == [.conflicted])
        #expect(texts(try await client.diff(of: status.unstaged[0], in: s.repo), .added).contains("side"))
    }

    @Test func binaryAndFailure() async throws {
        let s = try Sandbox()
        try s.write("a.bin", "a\0b"); try s.commit("first")
        let commit = try await client.log(.ref("HEAD"), limit: 1, in: s.repo)[0]
        let file = try await client.files(of: commit, in: s.repo)[0]
        #expect(try await client.diff(of: file, in: s.repo) == .message("Binary file"))
        await #expect(throws: GitError.self) { try await client.log(.ref("refs/heads/none"), limit: 1, in: s.repo) }
    }

    @Test func readingDoesNotTouchIndex() async throws {
        let s = try Sandbox()
        try s.write("a.txt", "a\n"); try s.commit("first")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: s.repo + "/a.txt")
        let before = try Data(contentsOf: URL(fileURLWithPath: s.repo + "/.git/index"))
        _ = try await client.status(in: s.repo)
        #expect(try Data(contentsOf: URL(fileURLWithPath: s.repo + "/.git/index")) == before)
    }
}

@Suite struct LayoutTests {
    @Test func listedDates() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
            calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
        }
        let now = date(2026, 12, 28, 15, 0)
        func listed(_ d: Date, _ base: Date? = nil) -> ListedDate { ListedDate(d, now: base ?? now, calendar: calendar) }
        #expect(listed(now - 59) == .relative(0, .second))
        #expect(listed(now - 60) == .relative(-1, .minute) && listed(now - 54 * 60) == .relative(-54, .minute))
        #expect(listed(now - 55 * 60) == .relative(-1, .hour) && listed(now - 115 * 60) == .relative(-2, .hour))
        // 日付が変わっていても、21 時間たつまでは時間で出す。そのあとは暦の日で数える
        #expect(listed(date(2026, 12, 27, 23, 0)) == .relative(-16, .hour))
        #expect(listed(date(2026, 12, 27, 9, 0)) == .relative(-1, .day) && listed(date(2026, 12, 26, 23, 0)) == .relative(-2, .day))
        #expect(listed(date(2026, 12, 28, 0, 5), date(2026, 12, 28, 23, 0)) == .relative(-23, .hour))
        #expect(listed(date(2026, 12, 23, 9, 0)) == .relative(-5, .day) && listed(date(2026, 12, 22, 9, 0)) == .relative(-1, .weekOfMonth))
        #expect(listed(date(2026, 11, 28, 9, 0)) == .relative(-4, .weekOfMonth) && listed(date(2026, 11, 27, 9, 0)) == .absolute("11/27"))
        #expect(listed(date(2025, 12, 28, 9, 0)) == .absolute("2025/12/28"))
        // 時計がずれていて、先の時刻になっているもの
        #expect(listed(now + 5 * 60) == .relative(5, .minute))
    }

    @Test func graphOfMerge() {
        let rows = CommitGraph.layout([
            Commit(sha: "m", parents: ["a", "b"]), Commit(sha: "a", parents: ["r"]),
            Commit(sha: "b", parents: ["r"]), Commit(sha: "r", parents: []),
        ])
        #expect(rows.map(\.lane) == [0, 0, 1, 0])
        #expect(rows[0].bottom == [.init(from: 0, to: 0), .init(from: 0, to: 1)])
        #expect(rows[2].bottom == [.init(from: 0, to: 0), .init(from: 1, to: 0)])
        #expect(rows[3].bottom.isEmpty)
        // 境目を通る線だけを数える。b の行は 2 本ぶんの幅でも、下の境目では 1 本に合流している
        #expect(rows.indices.dropLast().map { rows[$0].boundaryWidth(before: rows[$0 + 1]) } == [2, 2, 1])
        // 次の行で枝が増えても、その手前の境目には含めない
        let widening = CommitGraph.layout([Commit(sha: "t", parents: ["m"]), Commit(sha: "m", parents: ["a", "b"])])
        #expect(widening[1].width == 2 && widening[0].boundaryWidth(before: widening[1]) == 1)
    }

    @Test func stashGraphHasNoDanglingLanes() {
        // 上流だけにある新しいコミットは右に出し、手元の線を左端に保つ
        let split = CommitGraph.layout([Commit(sha: "r", parents: ["base"]), Commit(sha: "mine", parents: ["base"]), Commit(sha: "base", parents: [])], leading: "mine")
        #expect(split.map(\.lane) == [1, 0, 0])
        #expect(split[2].top == [.init(from: 0, to: 0), .init(from: 1, to: 0)])
        #expect(split[0].top.isEmpty && split[0].bottom == [.init(from: 1, to: 1)])
        // 取り込むだけでよいときは、上流の線が手元のコミットにつながる
        let ahead = CommitGraph.layout([Commit(sha: "r2", parents: ["r1"]), Commit(sha: "r1", parents: ["tip"]), Commit(sha: "tip", parents: ["old"]), Commit(sha: "old", parents: [])],
                                       leading: "tip", marked: ["r1", "r2"])
        #expect(ahead.map(\.lane) == [1, 1, 0, 0] && ahead.map(\.isMarked) == [true, true, false, false])
        #expect(ahead[1].bottom == [.init(from: 1, to: 0, isMarked: true)] && ahead[2].top == [.init(from: 0, to: 0, isMarked: true)])
        #expect(ahead[2].bottom == [.init(from: 0, to: 0)] && ahead[3].top == [.init(from: 0, to: 0)])
        #expect(ahead[0].merges(into: ahead[1]).isEmpty && ahead[1].merges(into: ahead[2]) == [.init(from: 1, to: 0, via: 0)])
        // 手元の線がすでに通っているところへ、横から合流する
        let beside = CommitGraph.layout([Commit(sha: "tip", parents: ["old"]), Commit(sha: "r1", parents: ["old"]), Commit(sha: "old", parents: [])],
                                        leading: "tip", marked: ["r1"])
        #expect(beside[0].merges(into: beside[1]).isEmpty && beside[1].merges(into: beside[2]) == [.init(from: 1, to: 0, via: 0)])
        // 間に手元のコミットをはさんでから合流する
        let apart = CommitGraph.layout([Commit(sha: "r1", parents: ["old"]), Commit(sha: "tip", parents: ["old"]), Commit(sha: "old", parents: [])],
                                       leading: "tip", marked: ["r1"])
        #expect(apart[0].merges(into: apart[1]).isEmpty && apart[1].merges(into: apart[2]).map(\.to) == [0])

        let rows = CommitGraph.layout([Commit(sha: "s", parents: ["a", "i", "u"]), Commit(sha: "a", parents: [])], firstParentOnly: true)
        #expect(rows.allSatisfy { $0.width == 1 })
    }
}

@Suite struct OutlineNavigatorTests {
    typealias Nav = OutlineNavigator<String>

    private func nav(folderOpen: Bool) -> Nav {
        Nav(nodes: [.item("wc"), .header("stashes", isOpen: false), .header("branches", isOpen: true),
                    .folder("feat", isOpen: folderOpen, parent: "branches")]
            + (folderOpen ? [.item("a", parent: "feat"), .item("b", parent: "feat")] : [])
            + [.item("main", parent: "branches")], hasPreviousPane: true)
    }

    @Test func upAndDownSkipOpenHeaders() {
        let n = nav(folderOpen: false)
        #expect(n.action(for: .down, at: .item("wc")) == .move(.group("stashes")))
        #expect(n.action(for: .down, at: .group("stashes")) == .move(.group("feat")))
        #expect(n.action(for: .down, at: .group("feat")) == .move(.item("main")))
        #expect(n.action(for: .down, at: .item("main")) == .none)
        #expect(n.action(for: .up, at: .group("feat")) == .move(.group("stashes")))
        #expect(n.action(for: .down, at: .item("a")) == .move(.item("wc")))  // 閉じたフォルダの中を選択中
    }

    @Test func rightOpensThenEntersThenLeaves() {
        #expect(nav(folderOpen: false).action(for: .right, at: .group("feat")) == .open("feat"))
        #expect(nav(folderOpen: true).action(for: .right, at: .group("feat")) == .move(.item("a")))
        #expect(nav(folderOpen: true).action(for: .right, at: .item("a")) == .nextPane)
    }

    @Test func leftClosesOrLeaves() {
        let n = nav(folderOpen: true)
        #expect(n.action(for: .left, at: .item("b")) == .previousPane)  // 閉じるのは、フォルダの行にいるときだけ
        #expect(n.action(for: .collapse, at: .item("b")) == .close("feat"))
        #expect(n.action(for: .left, at: .group("feat")) == .close("feat"))
        #expect(nav(folderOpen: false).action(for: .left, at: .group("feat")) == .previousPane)
        #expect(n.action(for: .left, at: .item("main")) == .previousPane)
        #expect(n.action(for: .collapse, at: .item("main")) == .close("branches"))
        #expect(n.action(for: .collapse, at: .item("wc")) == .none)
    }

    @Test func stashesBehaveLikeFolder() {
        func nav(_ isOpen: Bool) -> Nav {
            Nav(nodes: [.item("changes"), .folder("stashes", isOpen: isOpen)] + (isOpen ? [.item("s", parent: "stashes")] : []),
                hasPreviousPane: true)
        }
        #expect(nav(true).action(for: .left, at: .item("s")) == .previousPane)
        #expect(nav(true).action(for: .collapse, at: .item("s")) == .close("stashes"))
        #expect(nav(true).action(for: .up, at: .item("s")) == .move(.group("stashes")))
        #expect(nav(true).action(for: .down, at: .item("changes")) == .move(.group("stashes")))
        #expect(nav(true).action(for: .left, at: .group("stashes")) == .close("stashes"))
        #expect(nav(false).action(for: .left, at: .group("stashes")) == .previousPane)
    }

    @Test func firstPaneGoesUpToRepository() {
        let n = Nav(nodes: [.header("repo", isOpen: true), .item("main", parent: "repo")], hasPreviousPane: false)
        #expect(n.action(for: .left, at: .item("main")) == .move(.group("repo")))
        #expect(n.action(for: .left, at: .group("repo")) == .close("repo"))
        #expect(n.action(for: .right, at: .group("repo")) == .move(.item("main")))
    }
}

@Suite struct BranchGroupTests {
    private func branch(_ name: String) -> Branch {
        Branch(refName: "refs/" + name, name: name, sha: "", isHead: false, upstream: nil, ahead: 0, behind: 0,
               isUpstreamGone: false, worktreePath: nil)
    }
    private func describe(_ groups: [BranchGroup]) -> [String] {
        groups.map {
            switch $0 {
            case .single(let item): item.title
            case .folder(let name, let items): "\(name)[\(items.map(\.title).joined(separator: ","))]"
            }
        }
    }

    @Test func groupsOnlyWhenTwoOrMore() {
        let names = ["feat/app/login", "feat/x", "fix/typo", "main"]
        #expect(describe(BranchGroup.groups(names.map(branch))) == ["main", "feat[app/login,x]", "fix/typo"])
    }

    @Test func removesRemoteName() {
        let names = ["origin/feat/a", "origin/feat/b", "origin/main"]
        #expect(describe(BranchGroup.groups(names.map(branch), removing: "origin/")) == ["main", "feat[a,b]"])
    }

    @Test func putsNamesWithoutSlashFirst() {
        let names = ["develop", "feat/m2-commit", "main"]
        #expect(describe(BranchGroup.groups(names.map(branch))) == ["develop", "main", "feat/m2-commit"])
    }

    @Test func putsDefaultBranchOnTop() {
        let names = ["apple", "banana", "feature/apple", "feature/banana", "main"]
        #expect(describe(BranchGroup.groups(names.map(branch), first: "main")) == ["main", "apple", "banana", "feature[apple,banana]"])
        #expect(describe(BranchGroup.groups(names.map(branch), first: "feature/banana")) == ["feature/banana", "apple", "banana", "main", "feature/apple"])
        #expect(describe(BranchGroup.groups(names.map(branch), first: "gone")) == ["apple", "banana", "main", "feature[apple,banana]"])
    }

    @Test func findsDefaultBranch() {
        func refs(_ lines: [(ref: String, target: String)]) -> RefSnapshot {
            Parsers.refs(Data(lines.map { "\($0.ref)\0a\0\0 \0\0\0\0\($0.target)\0commit\0\0\0\n" }.joined().utf8))
        }
        let known = refs([("refs/heads/main", ""), ("refs/remotes/origin/HEAD", "refs/remotes/origin/release/1"), ("refs/remotes/origin/release/1", ""),
                          ("refs/remotes/fork/master", "")])
        #expect(known.defaultBranch() == "release/1")
        #expect(known.defaultBranch(ofRemote: "origin") == "release/1")
        #expect(known.defaultBranch(ofRemote: "fork") == "master")
        #expect(known.remotes.map(\.name) == ["origin/release/1", "fork/master"])
        #expect(refs([("refs/heads/master", ""), ("refs/heads/topic", "")]).defaultBranch() == "master")
        #expect(refs([("refs/heads/topic", "")]).defaultBranch() == nil)
    }
}

@Suite struct AvatarTests {
    @Test func githubRepositoryFromRemoteURL() {
        #expect(GitHubAvatars.repository(fromRemote: "git@github.com:owner/repo.git") == "owner/repo")
        #expect(GitHubAvatars.repository(fromRemote: "https://github.com/owner/re.po") == "owner/re.po")
        #expect(GitHubAvatars.repository(fromRemote: "ssh://git@github.com/owner/repo.git") == "owner/repo")
        #expect(GitHubAvatars.repository(fromRemote: "https://example.com/github.com/owner/repo") == nil)
        #expect(GitHubAvatars.repository(fromRemote: "https://github.com/owner/repo/../../x") == nil)
    }

    @Test func avatarFromNoreplyAddress() {
        #expect(GitHubAvatars.url(forNoreply: "123+name@users.noreply.github.com")?.absoluteString
                == "https://avatars.githubusercontent.com/u/123")
        #expect(GitHubAvatars.url(forNoreply: "name@example.com") == nil)
    }

    @Test func parsesCommitsResponse() {
        let json = """
        [{"commit":{"author":{"email":"A@example.com"}},"author":{"avatar_url":"https://avatars.githubusercontent.com/u/1?v=4"}},
         {"commit":{"author":{"email":"b@example.com"}},"author":null},
         {"commit":{"author":{"email":"c@example.com"}},"author":{"avatar_url":"https://evil.example/u/1"}}]
        """
        let page = GitHubAvatars.parse(Data(json.utf8))
        #expect(page?.urls.keys.sorted() == ["a@example.com"] && page?.count == 3)
        #expect(GitHubAvatars.parse(Data(#"{"message":"Not Found"}"#.utf8)) == nil)
    }

    /// 100 件そろっていれば続きがある。失敗は、空の結果と区別する
    @Test func loadsPagesWithGh() async throws {
        let s = try Sandbox(), gh = s.root + "/gh"
        func install(_ script: String) throws {
            try "#!/bin/bash\n\(script)\n".write(toFile: gh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        }
        let github = GitHubAvatars(client: GitClient(), gh: gh)
        try install("""
        item='{"commit":{"author":{"email":"a@example.com"}},"author":{"avatar_url":"https://avatars.githubusercontent.com/u/1"}}'
        case "$*" in *"page=2") echo "[$item]";; *) printf '['; for i in {1..99}; do printf '%s,' "$item"; done; echo "$item]";; esac
        """)
        #expect(await github.load(repository: "o/r", page: 1)?.hasMore == true)
        #expect(await github.load(repository: "o/r", page: 2)?.hasMore == false)
        try install("exit 1")
        #expect(await github.load(repository: "o/r", page: 2) == nil)
    }

    @Test func cachesOnDisk() throws {
        let s = try Sandbox()
        let cache = AvatarCache(directory: URL(fileURLWithPath: s.root + "/cache"))
        let url = try #require(URL(string: "https://avatars.githubusercontent.com/u/1?v=4"))
        #expect(cache.urls().isEmpty && cache.image(for: url) == nil)
        let key = AvatarCache.key("A@example.com")
        #expect(key == AvatarCache.key("a@example.com") && !key.contains("example"))
        cache.save([key: url, "x": try #require(URL(string: "https://evil.example/u/1"))])
        #expect(cache.urls() == [key: url])
        cache.store(Data([1]), for: url)
        #expect(cache.image(for: url)?.data == Data([1]) && cache.image(for: url)?.isStale == false)
        #expect(cache.image(for: url, now: .now + AvatarCache.lifetime + 60)?.isStale == true)
    }
}

@Suite struct InlineChangeTests {
    /// "-" と "+" で始まる行から差分を作り、変わった部分の文字を返す
    private func changes(_ texts: [String]) -> [String?] {
        let lines = texts.map { DiffLine(kind: $0.hasPrefix("+") ? .added : $0.hasPrefix("-") ? .removed : .context, text: String($0.dropFirst())) }
        return lines.indices.map { i in
            InlineChange.range(at: i) { lines.indices.contains($0) ? lines[$0] : nil }.map { (lines[i].text as NSString).substring(with: $0) }
        }
    }

    @Test func findsTheChangedPart() {
        #expect(changes([" a", "-if case .line = rows[row]", "+if case .line(let line) = rows[row]", " b"]) == [nil, nil, "(let line)", nil])
        #expect(changes(["-let a = 1", "-let bb = 2", "+let a = 3", "+let bb = 45", "+let c = 1"]) == ["1", "2", "3", "45", nil])
        #expect(changes(["-絵文字👨‍👩‍👧です", "+絵文字🎉です"]) == ["👨‍👩‍👧", "🎉"])
    }
    @Test func ignoresUnrelatedLines() {
        #expect(changes(["-        return view", "+        let x = 5"]) == [nil, nil])
        #expect(changes(["+one", "+two", " x", "-three"]) == [nil, nil, nil, nil])
        #expect(changes(["-same", "+same"]) == [nil, nil])
    }
}
