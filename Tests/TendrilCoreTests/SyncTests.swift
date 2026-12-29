import Foundation
import Testing
@testable import TendrilCore

/// 一時フォルダに作った仮のリモートだけを使う。外部には接続しない
@Suite struct SyncTests {
    let client = GitClient()

    /// repo が自分、root/you が他の人の作業場所
    private func sandbox(pushed: Bool = true) throws -> Sandbox {
        let s = try Sandbox()
        try s.git("init", "-q", "--bare", "-b", "main", s.root + "/remote.git")
        try configure(s, at: s.repo)
        try s.write("a.txt", "1\n2\n3\n4\n5\n6\n7\n8\n9\n"); try s.write("b.txt", "1\n"); try s.commit("first")
        try s.git("remote", "add", "origin", s.root + "/remote.git")
        if pushed {
            try s.git("push", "-q", "-u", "origin", "main")
            try s.git("clone", "-q", s.root + "/remote.git", s.root + "/you")
        }
        return s
    }
    private func configure(_ s: Sandbox, at path: String) throws {
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks"] { try s.git("config", key, value, at: path) }
    }
    private func theyPush(_ s: Sandbox, _ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: s.root + "/you/" + path))
        try s.git("add", "-A", at: s.root + "/you"); try s.git("commit", "-q", "-m", "theirs", at: s.root + "/you")
        try s.git("push", "-q", at: s.root + "/you")
    }
    private func remote(_ s: Sandbox, _ branch: String = "main") throws -> String {
        try s.git("rev-parse", "-q", "--verify", "refs/heads/" + branch, at: s.root + "/remote.git")
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func push(_ s: Sandbox, force: Bool = false) async throws -> PushResult {
        try await client.push(client.pushTarget(in: s.repo), force: force, in: s.repo)
    }
    private func head(_ s: Sandbox) throws -> String { try s.git("rev-parse", "HEAD") }

    // MARK: フェッチ・プル

    @Test func fetchUpdatesBehindAndPrunes() async throws {
        let s = try sandbox()
        try s.git("push", "-q", "origin", "main:gone"); try s.git("fetch", "-q")
        try s.git("branch", "-q", "-D", "gone", at: s.root + "/remote.git")
        try theyPush(s, "c.txt", "c\n")
        try s.write(".git/FETCH_HEAD", "keep\n")
        try await client.fetch(background: true, in: s.repo)
        #expect(read(s, ".git/FETCH_HEAD") == "keep\n")
        #expect(try await client.status(in: s.repo).behind == 1)
        #expect(try await client.refs(in: s.repo).remotes.map(\.name) == ["origin/main"])
        try await client.fetch(in: s.repo)
    }

    @Test func pullRebasesAndKeepsChanges() async throws {
        let s = try sandbox()
        #expect(try await client.pull(in: s.repo) == .upToDate)
        try theyPush(s, "c.txt", "c\n")
        try s.write("mine.txt", "m\n"); try s.commit("mine")
        try s.write("a.txt", "editing\n"); try s.write("new.txt", "n\n")
        #expect(try await client.pull(in: s.repo) == .updated)
        #expect(try s.git("log", "--format=%s") == "mine\ntheirs\nfirst")
        #expect(read(s, "a.txt") == "editing\n" && read(s, "new.txt") == "n\n" && read(s, "c.txt") == "c\n")
        #expect(try await client.stashes(in: s.repo).isEmpty)
    }

    @Test func pullReportsConflicts() async throws {
        // 編集中の変更だけが競合：取り込みは終わり、変更はスタッシュにも残る
        let s = try sandbox()
        try theyPush(s, "b.txt", "theirs\n"); try s.write("b.txt", "mine\n")
        #expect(try await client.pull(in: s.repo) == .changesConflicted)
        #expect(try head(s) == remote(s))
        #expect(try await client.stashes(in: s.repo).count == 1)
        // コミットどうしの競合：止まった状態のまま渡す
        let t = try sandbox()
        try theyPush(t, "b.txt", "theirs\n"); try t.write("b.txt", "mine\n"); try t.commit("mine")
        #expect(try await client.pull(in: t.repo) == .stopped)
        #expect(FileManager.default.fileExists(atPath: t.repo + "/.git/rebase-merge"))
        // 始められなかったときは、何も変わらない
        let u = try sandbox()
        try theyPush(u, "c.txt", "c\n"); try u.write("c.txt", "mine\n"); try u.write("a.txt", "editing\n")
        let before = try head(u)
        await #expect(throws: GitError.self) { try await client.pull(in: u.repo) }
        #expect(try head(u) == before)
        #expect(read(u, "c.txt") == "mine\n" && read(u, "a.txt") == "editing\n")
        #expect(try await client.stashes(in: u.repo).isEmpty)
    }

    // MARK: Rebase から抜ける

    @Test func abortGoesBackAndWarnsOnlyWhenWorkIsLost() async throws {
        let s = try sandbox()
        try theyPush(s, "b.txt", "theirs\n"); try s.write("b.txt", "mine\n"); try s.commit("mine"); try s.write("m.txt", "m\n"); try s.commit("mine2")
        try s.write("a.txt", "editing\n"); try s.write("new.txt", "n\n")
        let before = try head(s)
        #expect(try await client.status(in: s.repo).operation == nil)
        #expect(try await client.pull(in: s.repo) == .stopped)
        let status = try await client.status(in: s.repo)
        #expect(status.operation == OperationState(branch: "main", step: 1, total: 2, subject: "mine", onto: "origin/main") && status.conflictCount == 1)
        // 触っていなければ確認はいらない。関係のない新しいファイルは残る
        #expect(await !client.abortLosesWork(.rebase, in: s.repo))
        // 直しかけ、直してステージ済み、続けたあとは、確認がいる
        let conflicted = try #require(read(s, "b.txt"))
        try s.write("b.txt", "fixed\n")
        #expect(await client.abortLosesWork(.rebase, in: s.repo))
        try s.git("add", "b.txt")
        #expect(await client.abortLosesWork(.rebase, in: s.repo))
        #expect(conflicted.contains("<<<<<<<"))
        try await client.abortOperation(.rebase, in: s.repo)
        #expect(try head(s) == before && s.git("symbolic-ref", "--short", "HEAD") == "main")
        #expect(read(s, "b.txt") == "mine\n" && read(s, "a.txt") == "editing\n" && read(s, "new.txt") == "n\n")
        #expect(try await client.stashes(in: s.repo).isEmpty)
        #expect(try await client.status(in: s.repo).operation == nil)
    }

    @Test func abortWarnsAfterEarlierCommitsOrOverwrittenFiles() async throws {
        // 2 つ目で止まったとき：1 つ目を手で直したかもしれない
        let s = try sandbox()
        try theyPush(s, "b.txt", "theirs\n"); try s.write("m.txt", "m\n"); try s.commit("mine"); try s.write("b.txt", "mine\n"); try s.commit("mine2")
        #expect(try await client.pull(in: s.repo) == .stopped)
        #expect(try await client.status(in: s.repo).operation?.step == 2)
        #expect(await client.abortLosesWork(.rebase, in: s.repo))
        // 元のブランチにあるファイルと同じ名前で、新しく作ったファイル
        let t = try sandbox()
        try theyPush(t, "b.txt", "theirs\n"); try t.write("b.txt", "mine\n"); try t.commit("mine"); try t.write("later.txt", "1\n"); try t.commit("mine2")
        #expect(try await client.pull(in: t.repo) == .stopped)
        #expect(await !client.abortLosesWork(.rebase, in: t.repo))
        try t.write("later.txt", "new\n")
        #expect(await client.abortLosesWork(.rebase, in: t.repo))
    }

    /// 書き換えたあとの Pull は止める。ほかの人の変更があるときと、巻き戻しただけのときは、ふつうに取り込む
    @Test func pullStopsAfterRewriting() async throws {
        let s = try sandbox()
        try s.write("b.txt", "2\n"); try s.commit("second"); _ = try await push(s)
        let old = try head(s)
        try s.write("b.txt", "3\n"); try s.git("add", "-A"); try s.git("commit", "-q", "--amend", "-m", "amended")
        let new = try head(s)
        guard case .rewritten(let target) = try await client.pull(in: s.repo) else { Issue.record("止まるはず"); return }
        #expect(target.name == "origin/main")
        #expect(try head(s) == new && remote(s) == old)
        #expect(try await client.pull(evenIfRewritten: true, in: s.repo) == .stopped)
        try await client.abortOperation(.rebase, in: s.repo)
        guard case .forced = try await push(s, force: true) else { Issue.record("記録されない"); return }
        #expect(try await client.pull(in: s.repo) == .upToDate)
        // 巻き戻しただけ
        try s.git("reset", "-q", "--hard", "HEAD~1")
        #expect(try await client.pull(in: s.repo) == .updated)
        #expect(try head(s) == new)
        // 書き換えたあとに、ほかの人が続きを送っていた
        try s.git("fetch", "-q", at: s.root + "/you"); try s.git("reset", "-q", "--hard", "origin/main", at: s.root + "/you")
        try theyPush(s, "c.txt", "c\n")
        try s.git("commit", "-q", "--amend", "-m", "again")
        #expect(try await client.pull(in: s.repo) == .updated)
        #expect(read(s, "c.txt") == "c\n")
    }

    @Test func pullRefusesDuringMerge() async throws {
        let s = try sandbox()
        try s.git("switch", "-q", "-c", "side"); try s.write("side.txt", "s\n"); try s.commit("side")
        try s.git("switch", "-q", "main"); try s.git("merge", "-q", "--no-ff", "--no-commit", "side")
        try theyPush(s, "c.txt", "c\n")
        await #expect(throws: OperationError.self) { try await client.pull(in: s.repo) }
        #expect(FileManager.default.fileExists(atPath: s.repo + "/.git/MERGE_HEAD") && read(s, "side.txt") == "s\n")
    }

    @Test func logIncludesCommitsOnlyOnUpstream() async throws {
        let s = try sandbox()
        try theyPush(s, "c.txt", "c\n"); try s.write("mine.txt", "m\n"); try s.commit("mine")
        try await client.fetch(in: s.repo)
        let main = "refs/heads/main", upstream = "refs/remotes/origin/main"
        let log = try await client.log(.branch(main, upstream: upstream), limit: 10, in: s.repo)
        #expect(Set(log.map(\.subject)) == ["mine", "theirs", "first"] && log.last?.subject == "first")
        let missing = try await client.commits(in: upstream, notIn: main, limit: 10, worktree: s.repo)
        #expect(try missing == [remote(s)])
        #expect(try await client.commits(in: main, notIn: main, limit: 10, worktree: s.repo).isEmpty)
    }

    @Test func findsUnpushedCommits() async throws {
        let s = try sandbox()
        let main = "refs/heads/main", upstream = "refs/remotes/origin/main"
        try theyPush(s, "c.txt", "c\n"); try await client.fetch(in: s.repo)
        #expect(try await client.unpushedCommits(of: main, upstream: upstream, limit: 10, worktree: s.repo).isEmpty)
        try s.write("mine.txt", "m\n"); try s.commit("mine")
        #expect(try await client.unpushedCommits(of: main, upstream: upstream, limit: 10, worktree: s.repo) == [head(s)])
        // 上流の無いブランチでは、リモートにあるところまでは push 済みとする
        try s.git("switch", "-q", "--no-track", "-c", "topic", "origin/main"); try s.write("topic.txt", "t\n"); try s.commit("topic")
        #expect(try await client.unpushedCommits(of: "refs/heads/topic", upstream: nil, limit: 10, worktree: s.repo) == [head(s)])
    }

    // MARK: プッシュ

    @Test func firstPushSetsUpstream() async throws {
        let s = try sandbox(pushed: false)
        guard case .pushed = try await push(s) else { Issue.record("push されない"); return }
        #expect(try remote(s) == head(s))
        #expect(try await client.status(in: s.repo).upstream == "origin/main")
        guard case .upToDate = try await push(s) else { Issue.record("最新のはず"); return }
        try s.write("b.txt", "2\n"); try s.commit("second")
        guard case .pushed = try await push(s, force: true) else { Issue.record("上書きしない force は記録しない"); return }
    }

    @Test func knowsWhetherPushIsNeeded() async throws {
        func need(_ s: Sandbox) async throws -> PushNeed { try await client.pushNeed(refs: client.refs(in: s.repo), in: s.repo) }
        #expect(try await need(sandbox(pushed: false)) == .push)
        let s = try sandbox()
        #expect(try await need(s) == .none)
        // 未コミットの変更は、送るものに入らない
        try s.write("b.txt", "2\n")
        #expect(try await need(s) == .none)
        try s.git("checkout", "-q", "b.txt")
        // リモートだけが進んでいる
        try theyPush(s, "c.txt", "c\n"); try await client.fetch(in: s.repo)
        #expect(try await need(s) == .forceOnly)
        // 両方が進んでいる
        try s.write("b.txt", "2\n"); try s.commit("mine")
        #expect(try await need(s) == .push)
        // 差が無くても、同じ名前のリモートブランチがまだ無い
        try s.git("switch", "-q", "-c", "feat", "--track", "origin/main")
        #expect(try await need(s) == .push)
        _ = try await push(s)
        #expect(try await need(s) == .none)
        // 送り済みでも、統合できる Fixup がある
        try s.write("d.txt", "1\n"); try s.commit("D"); try s.write("d.txt", "2\n"); try s.commit("fixup! D")
        _ = try await push(s)
        #expect(try await need(s) == .push)
    }

    /// origin/main から作ったブランチを push しても、main は書き換えない
    @Test func neverPushesToDifferentName() async throws {
        let s = try sandbox()
        let main = try remote(s)
        try s.git("config", "push.default", "upstream")
        try s.git("switch", "-q", "-c", "feat/x", "--track", "origin/main"); try s.write("b.txt", "2\n"); try s.commit("feat")
        let target = try await client.pushTarget(in: s.repo)
        #expect(target.name == "origin/feat/x" && target.replacedUpstream == "origin/main")
        _ = try await client.push(target, in: s.repo)
        #expect(try remote(s) == main)
        #expect(try remote(s, "feat/x") == head(s))
        #expect(try await client.pushTarget(in: s.repo).replacedUpstream == nil)
    }

    /// push.default = matching でも、今のブランチだけを送る
    @Test func pushesOnlyCurrentBranch() async throws {
        let s = try sandbox()
        try s.git("branch", "other"); try s.git("push", "-q", "origin", "other")
        try s.git("config", "push.default", "matching")
        let other = try remote(s, "other")
        try s.git("switch", "-q", "other"); try s.write("b.txt", "o\n"); try s.commit("other")
        try s.git("switch", "-q", "main"); try s.write("b.txt", "2\n"); try s.commit("second")
        _ = try await push(s)
        #expect(try remote(s) == head(s))
        #expect(try remote(s, "other") == other)
    }

    @Test func choosesRemote() async throws {
        let s = try sandbox()
        try s.git("remote", "add", "fork", s.root + "/remote.git")
        #expect(try await client.pushTarget(in: s.repo).remote == "origin")
        // 取り込みは origin、送るのは fork。上流は変えない
        try s.git("config", "remote.pushDefault", "fork")
        let target = try await client.pushTarget(in: s.repo)
        #expect(target.remote == "fork" && target.replacedUpstream == nil && !target.setsUpstream)
        try s.git("remote", "remove", "origin"); try s.git("remote", "remove", "fork")
        #expect(await !client.hasRemote(in: s.repo))
        await #expect(throws: OperationError.self) { try await client.pushTarget(in: s.repo) }
        try s.git("switch", "-q", "--detach")
        await #expect(throws: OperationError.self) { try await client.pushTarget(in: s.repo) }
    }

    @Test func rejectedPushChangesNothing() async throws {
        let s = try sandbox()
        try theyPush(s, "c.txt", "c\n")
        let theirs = try remote(s)
        try s.write("b.txt", "2\n"); try s.commit("mine")
        await #expect(throws: OperationError.self) { try await push(s) }
        // 他の人の push を知らないままの force も、裏でフェッチしたあとの force も断られる
        await #expect(throws: OperationError.self) { try await push(s, force: true) }
        try await client.fetch(background: true, in: s.repo)
        await #expect(throws: OperationError.self) { try await push(s, force: true) }
        #expect(try remote(s) == theirs)
    }

    @Test func forcePushAndUndo() async throws {
        let s = try sandbox()
        let old = try head(s)
        try s.git("commit", "-q", "--amend", "-m", "amended")
        let new = try head(s)
        await #expect(throws: OperationError.self) { try await push(s) }
        guard case .forced(let entry) = try await push(s, force: true) else { Issue.record("記録されない"); return }
        #expect(try remote(s) == new)
        #expect(entry.pushedBranch == "origin/main" && !entry.movesHead)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try remote(s) == old)
        #expect(try head(s) == new)
        try await client.apply(entry, .redo, in: s.repo)
        #expect(try remote(s) == new)
        // 他の人が続きを push していたら、取り消さない
        try s.git("fetch", "-q", at: s.root + "/you"); try s.git("switch", "-q", "--detach", "origin/main", at: s.root + "/you")
        try s.git("commit", "-q", "--allow-empty", "-m", "theirs", at: s.root + "/you")
        try s.git("push", "-q", "origin", "HEAD:main", at: s.root + "/you")
        let theirs = try remote(s)
        #expect(theirs != new)
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try remote(s) == theirs)
    }

    /// 取り消したあとでも、もう一度 force push できる。
    /// git の --force-if-includes は、リモートの記録が変わった時刻より前の手元の履歴を見ないので、そのままでは断られる
    @Test func forcePushAgainAfterUndo() async throws {
        let s = try sandbox()
        let old = try head(s)
        try s.git("commit", "-q", "--amend", "-m", "amended")
        let new = try head(s)
        guard case .forced(let entry) = try await push(s, force: true) else { Issue.record("記録されない"); return }
        try await Task.sleep(for: .seconds(1.1))  // 履歴の時刻は秒単位
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try remote(s) == old)
        guard case .forced = try await push(s, force: true) else { Issue.record("記録されない"); return }
        #expect(try remote(s) == new)
    }

    @Test func hookFailureShowsReason() async throws {
        let s = try sandbox()
        try s.write(".git/hooks/pre-push", "#!/bin/sh\necho 'lint: NG' >&2\nexit 1\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo + "/.git/hooks/pre-push")
        let before = try remote(s)
        try s.write("b.txt", "2\n"); try s.commit("second")
        let error = await #expect(throws: GitError.self) { try await push(s) }
        #expect(error?.stderr.contains("lint: NG") == true)
        #expect(try remote(s) == before)
    }

    /// 返事の来ないリモートでも、中止すればすぐに終わる
    @Test func cancelStopsFetch() async throws {
        let s = try sandbox()
        try s.write("slow.sh", "#!/bin/sh\nexec sleep 20\n")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: s.repo + "/slow.sh")
        try s.git("config", "core.sshCommand", s.repo + "/slow.sh"); try s.git("remote", "set-url", "origin", "git@example.invalid:x/y.git")
        let client = client, repo = s.repo, start = ContinuousClock.now
        let task = Task { try await client.pull(in: repo) }
        try await Task.sleep(for: .milliseconds(500))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - start < .seconds(5))
    }
}
