import Foundation
import Testing
@testable import TendrilCore

@Suite struct BranchTests {
    let client = GitClient()

    private func sandbox() throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks"] { try s.git("config", key, value) }
        try s.write("a.txt", "1\n"); try s.commit("first")
        return s
    }
    /// origin に main と feat/x があり、手元には main だけがある
    private func withRemote() throws -> Sandbox {
        let s = try sandbox()
        try s.git("init", "-q", "--bare", "-b", "main", s.root + "/remote.git")
        try s.git("remote", "add", "origin", s.root + "/remote.git"); try s.git("push", "-qu", "origin", "main")
        try s.git("switch", "-qc", "feat/x"); try s.write("x.txt", "x\n"); try s.commit("x"); try s.git("push", "-q", "origin", "feat/x")
        try s.git("switch", "-q", "main"); try s.git("branch", "-qD", "feat/x")
        return s
    }
    /// ブランチ・設定・今いる場所・変更をまとめて比べる
    private func snapshot(_ s: Sandbox) throws -> String {
        try [s.git("for-each-ref", "--format=%(refname) %(objectname) %(upstream)", "refs/heads"),
             s.git("status", "--porcelain=v2", "--branch"), s.git("diff"), s.git("worktree", "list", "--porcelain")].joined(separator: "\n")
    }
    private func local(_ s: Sandbox, _ name: String) async throws -> Branch {
        try #require(try await client.refs(in: s.repo).locals.first { $0.name == name })
    }
    private func roundTrip(_ s: Sandbox, _ entry: UndoEntry?, from before: String) async throws {
        let entry = try #require(entry), after = try snapshot(s)
        #expect(before != after)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try snapshot(s) == after)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try snapshot(s) == before)
    }

    // MARK: 切り替え

    @Test func switchCarriesChangesAndUndoes() async throws {
        let s = try sandbox()
        try s.git("branch", "other")
        try s.write("a.txt", "edited\n")
        let before = try snapshot(s)
        let entry = try await client.switchBranch(to: "other", in: s.repo)
        #expect(try s.git("branch", "--show-current") == "other")
        #expect(try s.git("diff", "--name-only") == "a.txt")
        try await roundTrip(s, entry, from: before)
        #expect(try await client.switchBranch(to: "main", in: s.repo) == nil)
    }

    @Test func refusedSwitchChangesNothing() async throws {
        let s = try sandbox()
        try s.git("switch", "-qc", "other"); try s.write("a.txt", "2\n"); try s.write("new.txt", "n\n"); try s.commit("other"); try s.git("switch", "-q", "main")
        try s.write("a.txt", "edited\n")
        var before = try snapshot(s)
        let error = await #expect(throws: OperationError.self) { try await client.switchBranch(to: "other", in: s.repo) }
        #expect(error?.message.contains("a.txt") == true)
        #expect(try snapshot(s) == before)
        // 未追跡のファイルも上書きしない
        try s.git("checkout", "-q", "a.txt"); try s.write("new.txt", "mine\n")
        before = try snapshot(s)
        let untracked = await #expect(throws: OperationError.self) { try await client.switchBranch(to: "other", in: s.repo) }
        #expect(untracked?.message.contains("new.txt") == true)
        // 作って切り替えるときに断られたら、ブランチも残らない
        await #expect(throws: OperationError.self) { try await client.createBranch("made", from: .local("refs/heads/other"), switching: true, in: s.repo) }
        #expect(try snapshot(s) == before)
    }

    @Test func switchFromDetachedHeadAndUndo() async throws {
        let s = try sandbox()
        try s.write("a.txt", "2\n"); try s.commit("second"); try s.git("switch", "-q", "--detach", "HEAD~1")
        let before = try snapshot(s)
        try await roundTrip(s, try await client.switchBranch(to: "main", in: s.repo), from: before)
    }

    @Test func undoStopsIfTheBranchWasSwitchedElsewhere() async throws {
        let s = try sandbox()
        try s.git("branch", "other"); try s.git("branch", "third")
        let entry = try #require(try await client.switchBranch(to: "other", in: s.repo))
        try s.git("switch", "-q", "third")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try s.git("branch", "--show-current") == "third")
    }

    @Test func failingHookStillCountsAsSwitched() async throws {
        let s = try sandbox()
        try s.git("branch", "other")
        try s.write(".git/hooks/post-checkout", "#!/bin/sh\nexit 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo + "/.git/hooks/post-checkout")
        #expect(try await client.switchBranch(to: "other", in: s.repo) != nil)
        #expect(try s.git("branch", "--show-current") == "other")
        let path = s.root + "/repo.worktrees/main"
        _ = try await client.createWorktree(at: path, branch: "main", in: s.repo)
        #expect(FileManager.default.fileExists(atPath: path + "/a.txt"))
    }

    // MARK: 作成

    @Test func remoteBranchIsBroughtInWithUpstream() async throws {
        let s = try withRemote()
        let before = try snapshot(s)
        var refs = try await client.refs(in: s.repo)
        let remote = try #require(refs.remotes.first { $0.name == "origin/feat/x" })
        #expect(refs.checkout(ofRemote: remote) == .create(name: "feat/x"))
        let entry = try await client.createBranch("feat/x", from: .remote(remote.refName), switching: true, in: s.repo)
        #expect(try s.git("rev-parse", "--abbrev-ref", "HEAD@{upstream}") == "origin/feat/x")
        refs = try await client.refs(in: s.repo)
        #expect(refs.checkout(ofRemote: remote) == .existing(try await local(s, "feat/x")))
        try s.git("branch", "-q", "--unset-upstream", "feat/x")
        #expect(try await client.refs(in: s.repo).checkout(ofRemote: remote) == .unrelated(name: "feat/x"))
        try s.git("branch", "-q", "--set-upstream-to=origin/main", "feat/x")
        #expect(try await client.refs(in: s.repo).checkout(ofRemote: remote) == .unrelated(name: "feat/x"))
        try s.git("branch", "-q", "--set-upstream-to=origin/feat/x", "feat/x")
        try await roundTrip(s, entry, from: before)
    }

    @Test func createWithoutSwitching() async throws {
        let s = try sandbox()
        try s.git("config", "branch.autoSetupMerge", "always")
        let before = try snapshot(s)
        let entry = try await client.createBranch("copy", from: .local("refs/heads/main"), switching: false, in: s.repo)
        #expect(try s.git("branch", "--show-current") == "main")
        #expect(try await local(s, "copy").upstream == nil)
        try await roundTrip(s, entry, from: before)
        // 作ったあとにコミットが増えていたら、取り消しで消さない
        let head = try s.git("rev-parse", "HEAD")
        let again = try #require(try await client.createBranch("copy", from: .commit(head), switching: false, in: s.repo))
        try s.git("switch", "-q", "copy"); try s.write("b.txt", "b\n"); try s.commit("more"); try s.git("switch", "-q", "main")
        await #expect(throws: OperationError.self) { try await client.apply(again, .undo, in: s.repo) }
        #expect(try await local(s, "copy").name == "copy")
    }

    @Test func nameRulesMatchGit() throws {
        let names = ["ok", "feat/x", "日本語", "a.b", "a-", "-a", "a b", "a..b", ".a", "a/.b", "a.lock", "a.lock/b", "a.", "a/", "/a", "a//b",
                     "a~", "a^", "a:", "a?", "a*", "a[", "a\\", "a@{b", "a@b", "a\tb", "a\u{7f}", "", "HEAD", "x/HEAD", "a]", "絵文字🌱"]
        for name in names {
            let accepted = (try? Process.run(URL(fileURLWithPath: "/usr/bin/git"), arguments: ["check-ref-format", "--branch", name])).map {
                $0.waitUntilExit(); return $0.terminationStatus == 0
            }
            #expect((BranchNameProblem.find(in: name, existing: []) == nil) == accepted, "\(name.debugDescription)")
        }
        // git は受け付けるが、HEAD の別名とまぎらわしい
        #expect(BranchNameProblem.find(in: "@", existing: []) == .invalid)
        #expect(BranchNameProblem.find(in: "Main", existing: ["main"]) == .exists)
        #expect(BranchNameProblem.find(in: "feat/x", existing: ["feat"]) == .overlaps("feat"))
        #expect(BranchNameProblem.find(in: "feat", existing: ["feat/x"]) == .overlaps("feat/x"))
        #expect(BranchNameProblem.find(in: "feature", existing: ["feat"]) == nil)
    }

    // MARK: 削除

    @Test func deleteKeepsSettingsForUndo() async throws {
        let s = try withRemote()
        try s.git("branch", "-q", "--track", "feat/x", "origin/feat/x"); try s.git("branch", "feat/x.y")
        try s.git("config", "branch.feat/x.description", "二行の\n説明"); try s.git("config", "branch.feat/x.y.remote", "other")
        let before = try snapshot(s), config = try s.git("config", "--local", "--list")
        let branch = try await local(s, "feat/x")
        #expect(await client.isMerged(branch, in: s.repo))
        let entry = try await client.deleteBranch(branch, in: s.repo)
        #expect(try s.git("config", "branch.feat/x.y.remote") == "other")
        try await roundTrip(s, entry, from: before)
        #expect(try s.git("config", "--local", "--list").split(separator: "\n").sorted() == config.split(separator: "\n").sorted())
    }

    @Test func unmergedAndChangedBranches() async throws {
        let s = try sandbox()
        try s.git("switch", "-qc", "work"); try s.write("w.txt", "w\n"); try s.commit("work"); try s.git("switch", "-q", "main")
        let branch = try await local(s, "work")
        #expect(await !client.isMerged(branch, in: s.repo))
        try s.git("branch", "-qf", "work", "main")
        await #expect(throws: OperationError.self) { try await client.deleteBranch(branch, in: s.repo) }
        #expect(try await local(s, "work").name == "work")
    }

    // MARK: Worktree

    private func repository(_ s: Sandbox) async throws -> Repository { try #require(try await client.repository(at: s.repo)) }

    // MARK: 上流

    @Test func upstreamIsSetChangedAndRemoved() async throws {
        let s = try withRemote()
        func upstream() async throws -> String? { try await local(s, "main").upstream }
        // 変える
        var before = try snapshot(s)
        try await roundTrip(s, client.setUpstream(of: local(s, "main"), to: "refs/remotes/origin/feat/x", in: s.repo), from: before)
        #expect(try await upstream() == "origin/main")
        // 外す。ほかの設定は残す
        try s.git("config", "branch.main.description", "memo")
        try await roundTrip(s, client.setUpstream(of: local(s, "main"), to: nil, in: s.repo), from: before)
        _ = try await client.setUpstream(of: local(s, "main"), to: nil, in: s.repo)
        #expect(try await upstream() == nil)
        #expect(try s.git("config", "branch.main.description") == "memo")
        #expect(try await client.setUpstream(of: local(s, "main"), to: nil, in: s.repo) == nil)
        // 無いところに付ける。autoSetupRebase で増える設定も戻す
        try s.git("config", "branch.autoSetupRebase", "always")
        before = try snapshot(s)
        let config = try s.git("config", "--local", "--list")
        try await roundTrip(s, client.setUpstream(of: local(s, "main"), to: "refs/remotes/origin/main", in: s.repo), from: before)
        #expect(try s.git("config", "--local", "--list") == config)
    }

    @Test func goneUpstreamIsRemovedAndOutsideChangeStopsUndo() async throws {
        let s = try withRemote()
        try s.git("branch", "--track", "x", "origin/feat/x"); try s.git("update-ref", "-d", "refs/remotes/origin/feat/x")
        #expect(try await local(s, "x").isUpstreamGone)
        let entry = try #require(try await client.setUpstream(of: local(s, "x"), to: nil, in: s.repo))
        #expect(try await local(s, "x").upstream == nil)
        // 外で付け直されていたら、取り消さない
        try s.git("branch", "-q", "--set-upstream-to=origin/main", "x")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try await local(s, "x").upstream == "origin/main")
    }

    @Test func worktreePaths() async throws {
        let s = try sandbox()
        let base = s.repo + ".worktrees"
        #expect(GitClient.worktreePath(for: "feat/x", of: try await repository(s), base: "") == base + "/feat-x")
        #expect(GitClient.worktreePath(for: "feat/x", of: try await repository(s), base: s.root) == s.root + "/repo/feat-x")
        try s.git("worktree", "add", "-q", "-b", "one", base + "/feat-x")
        #expect(GitClient.worktreePath(for: "feat/x", of: try await repository(s), base: "") == base + "/feat-x-2")
        // フォルダが消えていても、一覧に残っている場所は避ける
        try FileManager.default.removeItem(atPath: base + "/feat-x")
        #expect(GitClient.worktreePath(for: "feat/x", of: try await repository(s), base: "") == base + "/feat-x-2")
    }

    @Test func createWorktreeAndUndo() async throws {
        let s = try withRemote()
        let before = try snapshot(s), path = s.repo + ".worktrees/feat-x"
        let entry = try await client.createWorktree(at: path, newBranch: "feat/x", from: .remote("refs/remotes/origin/feat/x"), in: s.repo)
        #expect(FileManager.default.fileExists(atPath: path + "/x.txt"))
        #expect(try await local(s, "feat/x").upstream == "origin/feat/x")
        try await roundTrip(s, entry, from: before)
        #expect(!FileManager.default.fileExists(atPath: s.repo + ".worktrees"))

        // git が無視するファイルでも、置いてあれば消さない
        try await client.apply(entry, .redo, in: s.repo)
        try s.write(".git/info/exclude", "*.log\n")
        try Data("log".utf8).write(to: URL(fileURLWithPath: path + "/out.log"))
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(FileManager.default.fileExists(atPath: path + "/out.log"))
        #expect(try await local(s, "feat/x").worktreePath == path)
    }

    @Test func failedWorktreeLeavesNoBranch() async throws {
        let s = try sandbox()
        try s.write("blocked/file", "x")
        let before = try snapshot(s)
        await #expect(throws: (any Error).self) {
            try await client.createWorktree(at: s.repo + "/blocked", newBranch: "new", from: .local("refs/heads/main"), in: s.repo)
        }
        #expect(try snapshot(s) == before)
    }

    @Test func deleteWorktreeWithBranchAndUndo() async throws {
        let s = try sandbox()
        let path = s.repo + ".worktrees/w"
        try s.git("worktree", "add", "-q", "-b", "w", path)
        let before = try snapshot(s)
        let tree = try #require(try await repository(s).worktrees.last)
        let check = try await client.checkRemoval(of: tree, in: s.repo)
        #expect(check.mergedBranch?.name == "w" && !check.losesWork)
        let entry = try await client.deleteWorktree(tree, force: false, branch: check.mergedBranch, in: s.repo)
        #expect(try await client.refs(in: s.repo).locals.map(\.name) == ["main"])
        try await roundTrip(s, entry, from: before)
    }

    @Test func dirtyWorktreeNeedsForce() async throws {
        let s = try sandbox()
        let path = s.repo + ".worktrees/w"
        try s.git("worktree", "add", "-q", "--detach", path)
        try Data("new".utf8).write(to: URL(fileURLWithPath: path + "/new.txt"))
        try s.git("commit", "-q", "--allow-empty", "-m", "loose", at: path)
        let tree = try #require(try await repository(s).worktrees.last)
        let check = try await client.checkRemoval(of: tree, in: s.repo)
        #expect(check.changes == 1 && check.hasLooseCommits && check.mergedBranch == nil)
        await #expect(throws: (any Error).self) { try await client.deleteWorktree(tree, force: false, in: s.repo) }
        #expect(FileManager.default.fileExists(atPath: path + "/new.txt"))
        let entry = try #require(try await client.deleteWorktree(tree, force: true, in: s.repo))
        #expect(!FileManager.default.fileExists(atPath: path))
        // コミットは戻り、未コミットの変更は戻らない
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try s.git("log", "-1", "--format=%s", at: path) == "loose")
        #expect(!FileManager.default.fileExists(atPath: path + "/new.txt"))
    }

    @Test func missingWorktreeIsForgotten() async throws {
        let s = try sandbox()
        let base = s.repo + ".worktrees"
        try s.git("worktree", "add", "-q", "-b", "one", base + "/one"); try s.git("worktree", "add", "-q", "-b", "two", base + "/two")
        try FileManager.default.removeItem(atPath: base + "/one")
        let trees = try await repository(s).worktrees
        let missing = try #require(trees.first { $0.isMissing })
        try await client.forgetWorktree(missing, in: s.repo)
        #expect(try await repository(s).worktrees.map(\.branch) == ["main", "two"])
        let present = try #require(trees.last)
        await #expect(throws: OperationError.self) { try await client.forgetWorktree(present, in: s.repo) }
        #expect(FileManager.default.fileExists(atPath: base + "/two"))
    }

    // MARK: 名前の変更

    @Test(arguments: ["topic", "feat/X", "feat/x/more", "Feat/x"])
    func renameKeepsSettingsAndUndoes(_ name: String) async throws {
        let s = try withRemote()
        try s.git("switch", "-qc", "feat/x", "--track", "origin/feat/x"); try s.git("config", "branch.feat/x.description", "memo")
        try s.write("a.txt", "edited\n")
        let before = try snapshot(s), entry = try #require(try await client.renameBranch(local(s, "feat/x"), to: name, in: s.repo))
        let branch = try await local(s, name)
        #expect(try await client.refs(in: s.repo).locals.count == 2)
        #expect(branch.isHead && branch.upstream == "origin/feat/x" && entry.renamedBranch?.to == name)
        #expect(try s.git("config", "branch.\(name).description") == "memo")
        // 次のプッシュは、確認してから新しい名前で送る
        #expect(try await client.pushTarget(in: s.repo).replacedUpstream == "origin/feat/x")
        try await roundTrip(s, entry, from: before)
        // コミットが増えていても戻せる
        try await client.apply(entry, .redo, in: s.repo)
        try s.commit("more"); let head = try s.git("rev-parse", "HEAD")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try await local(s, "feat/x").sha == head)
        #expect(try await client.renameBranch(local(s, "feat/x"), to: "feat/x", in: s.repo) == nil)
    }

    @Test func renameElsewhereAndRefusals() async throws {
        let s = try sandbox()
        try s.git("branch", "taken"); try s.git("worktree", "add", "-q", s.root + "/tree", "-b", "other")
        let entry = try #require(try await client.renameBranch(local(s, "other"), to: "renamed", in: s.repo))
        #expect(try await client.headPosition(in: s.root + "/tree") == .branch("renamed"))
        // 元の名前のブランチが新しくできていたら戻さない
        try s.git("branch", "other")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        let renamed = try await local(s, "renamed"), before = try snapshot(s)
        await #expect(throws: GitError.self) { _ = try await client.renameBranch(renamed, to: "taken", in: s.repo) }
        await #expect(throws: OperationError.self) { _ = try await client.renameBranch(renamed, to: "-bad", in: s.repo) }
        #expect(try snapshot(s) == before)
        // 途中の Rebase で使っているもの
        try s.write("a.txt", "main\n"); try s.commit("main")
        let tree = s.root + "/tree"
        try s.git("-C", tree, "commit", "-q", "--allow-empty", "-m", "e"); try Data("tree\n".utf8).write(to: URL(fileURLWithPath: tree + "/a.txt"))
        try s.git("-C", tree, "commit", "-qam", "tree"); _ = try? s.git("-C", tree, "rebase", "main")
        let busy = try await local(s, "renamed")
        await #expect(throws: OperationError.self) { _ = try await client.renameBranch(busy, to: "free", in: s.repo) }
    }

    // MARK: リモートのブランチの削除

    @Test func deleteRemoteBranchAndRestore() async throws {
        let s = try withRemote()
        func remote() async throws -> Branch { try #require(try await client.refs(in: s.repo).remotes.first { $0.name == "origin/feat/x" }) }
        func onServer() throws -> String { try s.git("ls-remote", "origin", "refs/heads/feat/x") }
        var branch = try await remote()
        #expect(try await client.looseCommitCount(ofRemote: branch, in: s.repo) == 1)
        try s.git("branch", "-q", "feat/x", "origin/feat/x")
        #expect(try await client.looseCommitCount(ofRemote: branch, in: s.repo) == 0)
        try s.git("branch", "-qD", "feat/x"); try s.git("push", "-q", "origin", "origin/feat/x:refs/heads/copy")
        #expect(try await client.looseCommitCount(ofRemote: branch, in: s.repo) == 0)

        try s.git("branch", "-q", "--track", "feat/x", "origin/feat/x")
        let entry = try await client.deleteRemoteBranch(branch, in: s.repo)
        #expect(try onServer().isEmpty && entry.deletesRemoteBranch && entry.pushedBranch == "origin/feat/x")
        #expect(try await local(s, "feat/x").isUpstreamGone)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try onServer().hasPrefix(branch.sha))
        let restored = try await local(s, "feat/x")
        #expect(restored.upstream == "origin/feat/x" && !restored.isUpstreamGone)
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try onServer().isEmpty)
        // 同じ名前のブランチができていたら、上書きしない
        try s.git("push", "-q", "origin", "main:refs/heads/feat/x")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        // 見たあとにリモートが進んでいたら、消さない
        branch = try await remote()
        try s.git("push", "-q", s.root + "/remote.git", "+" + s.git("rev-parse", "feat/x") + ":refs/heads/feat/x")
        await #expect(throws: OperationError.self) { _ = try await client.deleteRemoteBranch(branch, in: s.repo) }
        #expect(try !onServer().isEmpty)
    }
}
