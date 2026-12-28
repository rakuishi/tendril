import Foundation
import Testing
@testable import TendrilCore

@Suite struct PickTests {
    let client = GitClient()

    /// main は b.txt を変えている。feat には、b.txt を変えるもの（mine）、競合しないもの（next、last）が順にある
    private func sandbox(on branch: String = "main", message: String = "mine") throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks"] { try s.git("config", key, value) }
        try s.write("a.txt", "1\n"); try s.write("b.txt", "1\n"); try s.commit("first")
        try s.git("switch", "-qc", "feat")
        try s.write("b.txt", "mine\n"); try s.git("add", "-A")
        try s.git("commit", "-q", "--cleanup=verbatim", "--author=Other <other@example.com>", "-m", message)
        try s.write("n.txt", "n\n"); try s.commit("next")
        try s.write("l.txt", "l\n"); try s.commit("last")
        try s.git("switch", "-q", "main"); try s.write("b.txt", "theirs\n"); try s.commit("theirs")
        try s.git("switch", "-q", branch)
        return s
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func log(_ s: Sandbox) throws -> String { try s.git("log", "--format=%s") }
    private func head(_ s: Sandbox) throws -> String { try s.git("rev-parse", "HEAD") }
    private func status(_ s: Sandbox) async throws -> WorkingStatus { try await client.status(in: s.repo) }
    private func state(_ s: Sandbox) async throws -> OperationState { try #require(try await status(s).operation) }
    /// 履歴に出ている順（新しいものが先）で返す
    private func commits(_ s: Sandbox, _ subjects: String..., of ref: String = "refs/heads/feat") async throws -> [Commit] {
        let found = try await client.log(.ref(ref), limit: 100, in: s.repo).filter { subjects.contains($0.subject) }
        #expect(found.count == subjects.count)
        return found
    }
    private func entry(_ outcome: OperationOutcome) throws -> UndoEntry {
        guard case .finished(let entry) = outcome.result else { throw OperationError("終わっていない：\(outcome)") }
        return try #require(entry)
    }
    private func expectStopped(_ outcome: OperationOutcome) { if case .stopped = outcome.result {} else { Issue.record("止まっていない：\(outcome)") } }
    private func resolve(_ s: Sandbox, _ text: String = "both\n") async throws {
        try s.write("b.txt", text)
        _ = try await client.markResolved(status(s).files, in: s.repo)
    }

    @Test func picksInOrderAndUndoesAtOnce() async throws {
        let s = try sandbox(), before = try head(s)
        // 未ステージの変更は、重ならなければ残る
        try s.write("a.txt", "editing\n")
        let outcome = try await client.pick(commits(s, "next", "last"), .cherryPick, in: s.repo)
        let entry = try entry(outcome), after = try head(s)
        #expect(outcome.skipped == 0 && entry.title == "Cherry-pick")
        #expect(try log(s) == "last\nnext\ntheirs\nfirst")
        for (direction, sha) in [(UndoDirection.undo, before), (.redo, after), (.undo, before)] {
            try await client.apply(entry, direction, in: s.repo)
            #expect(try head(s) == sha && read(s, "a.txt") == "editing\n")
            #expect((read(s, "l.txt") == nil) == (sha == before))
        }
        #expect(try await status(s).operation == nil)
    }

    @Test func revertsNewestFirst() async throws {
        let s = try sandbox(on: "feat")
        // 同じ行を続けて変えているので、新しい順でないと競合する
        try s.write("n.txt", "n2\n"); try s.commit("next2")
        let before = try head(s)
        let entry = try entry(await client.pick(commits(s, "next", "next2"), .revert, in: s.repo))
        #expect(entry.title == "Revert" && read(s, "n.txt") == nil)
        #expect(try log(s).hasPrefix("Revert \"next\"\nRevert \"next2\"\nnext2\n"))
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before && read(s, "n.txt") == "n2\n")
    }

    @Test func continuesSingleConflictKeepingMessageAndAuthor() async throws {
        // # で始まる行も、コメントとして消さない
        let s = try sandbox(message: "#12 mine\n\n# note\nbody"), before = try head(s)
        expectStopped(try await client.pick(commits(s, "#12 mine"), .cherryPick, in: s.repo))
        let state = try await state(s)
        #expect(state.kind == .cherryPick && state.branch == "main" && state.step == 1 && state.total == 1 && state.subject == "#12 mine")
        // 競合が残っているうちは続けない
        await #expect(throws: OperationError.self) { try await client.continueOperation(state, in: s.repo) }
        try await resolve(s)
        #expect(try await self.state(s).resolved == 1)
        let entry = try entry(await client.continueOperation(state, in: s.repo))
        #expect(try s.git("log", "-1", "--format=%an%n%B") == "Other\n#12 mine\n\n# note\nbody")
        #expect(try await status(s).operation == nil && read(s, "b.txt") == "both\n")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before && read(s, "b.txt") == "theirs\n")
    }

    @Test func continuesInTheMiddle() async throws {
        let s = try sandbox(), before = try head(s)
        expectStopped(try await client.pick(commits(s, "mine", "next", "last"), .cherryPick, in: s.repo))
        let state = try await state(s)
        #expect(state.step == 1 && state.total == 3 && state.subject == "mine")
        try await resolve(s)
        let entry = try entry(await client.continueOperation(state, in: s.repo))
        #expect(try log(s) == "last\nnext\nmine\ntheirs\nfirst")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before)
        // 続けて 2 回押したときなど、違う場所では何もしない
        await #expect(throws: OperationError.self) { try await client.continueOperation(state, in: s.repo) }
    }

    @Test func conflictOnTheLastRevert() async throws {
        let s = try sandbox(on: "feat")
        try s.write("b.txt", "later\n"); try s.commit("later")
        let before = try head(s)
        expectStopped(try await client.pick(commits(s, "mine", "last"), .revert, in: s.repo))
        let state = try await state(s)
        #expect(state.kind == .revert && state.step == 2 && state.total == 2 && state.subject == "mine")
        #expect(await client.abortLosesWork(.revert, in: s.repo))
        try await resolve(s)
        let entry = try entry(await client.continueOperation(state, in: s.repo))
        #expect(try log(s).hasPrefix("Revert \"mine\"\nRevert \"last\"\nlater\n"))
        #expect(try await status(s).operation == nil)
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before)
    }

    @Test func skipLeavesTheCommitOut() async throws {
        let s = try sandbox(), before = try head(s)
        expectStopped(try await client.pick(commits(s, "mine", "next"), .cherryPick, in: s.repo))
        let outcome = try await client.skipOperation(state(s), in: s.repo)
        // 自分で飛ばしたものは数えない
        #expect(outcome.skipped == 0)
        #expect(try log(s) == "next\ntheirs\nfirst" && read(s, "b.txt") == "theirs\n")
        try await client.apply(try entry(outcome), .undo, in: s.repo)
        #expect(try head(s) == before)
        // 1 件だけなら、何も残らない
        expectStopped(try await client.pick(commits(s, "mine"), .cherryPick, in: s.repo))
        if case .upToDate = try await client.skipOperation(state(s), in: s.repo).result {} else { Issue.record("変わらないはず") }
        #expect(try await status(s).operation == nil && head(s) == before)
    }

    @Test func emptyCommitsAreSkippedAndCounted() async throws {
        let s = try sandbox()
        _ = try await client.pick(commits(s, "next"), .cherryPick, in: s.repo)
        let picked = try await client.pick(commits(s, "next", "last"), .cherryPick, in: s.repo)
        #expect(picked.skipped == 1)
        _ = try entry(picked)
        #expect(try log(s) == "last\nnext\ntheirs\nfirst")
        let again = try await client.pick(commits(s, "next", "last"), .cherryPick, in: s.repo)
        #expect(again.skipped == 2)
        if case .upToDate = again.result {} else { Issue.record("変わらないはず") }

        // 打ち消し済みのもの。1 件だけのときと、途中にあるとき
        let main = "refs/heads/main"
        _ = try await client.pick(commits(s, "next", of: main), .revert, in: s.repo)
        let single = try await client.pick(commits(s, "next", of: main), .revert, in: s.repo)
        #expect(single.skipped == 1)
        if case .upToDate = single.result {} else { Issue.record("変わらないはず") }
        let both = try await client.pick(commits(s, "next", "last", of: main), .revert, in: s.repo)
        #expect(both.skipped == 1)
        _ = try entry(both)
        #expect(try log(s).hasPrefix("Revert \"last\"\nRevert \"next\"\nlast\n"))
        #expect(try await status(s).operation == nil)
    }

    @Test func resolvingToNothingSkips() async throws {
        let s = try sandbox()
        expectStopped(try await client.pick(commits(s, "mine", "next"), .cherryPick, in: s.repo))
        try await resolve(s, "theirs\n")
        let outcome = try await client.continueOperation(state(s), in: s.repo)
        #expect(outcome.skipped == 1)
        #expect(try log(s) == "next\ntheirs\nfirst")
    }

    @Test func refusesWithoutLosingChanges() async throws {
        let s = try sandbox(), before = try head(s)
        // ステージ済みの変更があれば、始めない
        try s.write("a.txt", "staged\n"); try s.git("add", "a.txt")
        await #expect(throws: OperationError.self) { try await client.pick(commits(s, "next", "last"), .cherryPick, in: s.repo) }
        #expect(try s.git("diff", "--cached", "--name-only") == "a.txt" && head(s) == before)
        try s.git("reset", "-q")
        // 途中のコミットが未ステージの変更と重なったら、始める前に戻す
        try s.write("l.txt", "editing\n")
        await #expect(throws: OperationError.self) { try await client.pick(commits(s, "next", "last"), .cherryPick, in: s.repo) }
        #expect(try head(s) == before && read(s, "l.txt") == "editing\n" && read(s, "a.txt") == "staged\n" && read(s, "n.txt") == nil)
        #expect(try await status(s).operation == nil)
        // ブランチにいないとき
        try s.git("switch", "-q", "--detach")
        await #expect(throws: OperationError.self) { try await client.pick(commits(s, "next"), .cherryPick, in: s.repo) }
    }

    @Test func abortGoesBack() async throws {
        let s = try sandbox(), before = try head(s)
        expectStopped(try await client.pick(commits(s, "mine"), .cherryPick, in: s.repo))
        #expect(await !client.abortLosesWork(.cherryPick, in: s.repo))
        try s.write("b.txt", "both\n")
        #expect(await client.abortLosesWork(.cherryPick, in: s.repo))
        try await client.abortOperation(.cherryPick, in: s.repo)
        #expect(try head(s) == before && read(s, "b.txt") == "theirs\n")
        #expect(try await status(s).operation == nil)
    }

    /// Worktree では .git がファイルになっている
    @Test func worksInWorktree() async throws {
        let s = try sandbox(on: "feat"), path = s.repo + "-wt"
        defer { try? FileManager.default.removeItem(atPath: path) }
        try s.git("worktree", "add", "-q", path, "main")
        expectStopped(try await client.pick(commits(s, "mine"), .cherryPick, in: path))
        let state = try #require(try await client.status(in: path).operation)
        #expect(state.kind == .cherryPick && state.branch == "main")
        #expect(try await status(s).operation == nil)
        try await client.abortOperation(.cherryPick, in: path)
        #expect(try await client.status(in: path).operation == nil)
    }

    @Test func mergeFromTerminalIsFinishedByCommit() async throws {
        let s = try sandbox()
        _ = try? s.git("merge", "feat")
        let state = try await state(s)
        #expect(state.kind == .merge && state.branch == "main" && state.onto == "feat" && state.message == "Merge branch 'feat'")
        #expect(await !client.abortLosesWork(.merge, in: s.repo))
        await #expect(throws: OperationError.self) { try await client.continueOperation(state, in: s.repo) }
        // 今のブランチの内容に決めると、ステージ済みの変更は無くてもコミットできる
        try await resolve(s)
        #expect(await client.abortLosesWork(.merge, in: s.repo))
        // 親が 2 つのコミットは、⌘Z では戻せない
        #expect(try await client.commit(message: state.message ?? "", in: s.repo) == nil)
        #expect(try s.git("log", "-1", "--format=%s %p").split(separator: " ").count == 5)
        #expect(try await status(s).operation == nil)
        // やめる
        try s.git("reset", "-q", "--hard", "HEAD~"); _ = try? s.git("merge", "feat")
        try await client.abortOperation(.merge, in: s.repo)
        #expect(try await status(s).operation == nil && read(s, "b.txt") == "theirs\n")
    }

    @Test func commitFromTerminalInTheMiddle() async throws {
        let s = try sandbox()
        expectStopped(try await client.pick(commits(s, "mine", "next", "last"), .cherryPick, in: s.repo))
        try s.write("b.txt", "both\n"); try s.git("commit", "-qam", "by hand")
        let state = try await state(s)
        #expect(state.step == 2 && state.total == 3 && state.subject == "next")
        await #expect(throws: OperationError.self) { try await client.skipOperation(state, in: s.repo) }
        _ = try entry(await client.continueOperation(state, in: s.repo))
        #expect(try log(s) == "last\nnext\nby hand\ntheirs\nfirst")
    }
}
