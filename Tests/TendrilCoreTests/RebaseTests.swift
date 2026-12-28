import Foundation
import Testing
@testable import TendrilCore

@Suite struct RebaseTests {
    let client = GitClient()
    let main = "refs/heads/main"

    /// main と feat が、どちらも b.txt を変えている。feat には、そのあとに競合しないコミットもある
    private func sandbox(conflicting: Bool = true, message: String = "mine") throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks"] { try s.git("config", key, value) }
        try s.write("a.txt", "1\n"); try s.write("b.txt", "1\n"); try s.commit("first")
        try s.git("switch", "-qc", "feat")
        try s.write(conflicting ? "b.txt" : "m.txt", "mine\n"); try s.git("add", "-A"); try s.git("commit", "-q", "--cleanup=verbatim", "-m", message)
        try s.write("n.txt", "n\n"); try s.commit("next")
        try s.git("switch", "-q", "main"); try s.write("b.txt", "theirs\n"); try s.commit("theirs"); try s.git("switch", "-q", "feat")
        return s
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func log(_ s: Sandbox) throws -> String { try s.git("log", "--format=%s") }
    private func head(_ s: Sandbox) throws -> String { try s.git("rev-parse", "HEAD") }
    private func state(_ s: Sandbox) async throws -> OperationState { try #require(try await client.status(in: s.repo).operation) }
    private func entry(_ result: OperationResult) throws -> UndoEntry {
        guard case .finished(let entry) = result else { throw OperationError("終わっていない：\(result)") }
        return try #require(entry)
    }
    private func expectStopped(_ result: OperationResult) { if case .stopped = result {} else { Issue.record("止まっていない：\(result)") } }
    private func resolve(_ s: Sandbox, _ text: String = "both\n") async throws -> UndoEntry? {
        try s.write("b.txt", text)
        return try await client.markResolved(client.status(in: s.repo).files, in: s.repo)
    }

    @Test func rebaseKeepsChangesAndUndoes() async throws {
        let s = try sandbox(conflicting: false)
        let before = try head(s)
        try s.write("a.txt", "editing\n"); try s.write("new.txt", "new\n")
        let entry = try entry(await client.rebase(onto: main, in: s.repo))
        #expect(try log(s) == "next\nmine\ntheirs\nfirst")
        let after = try head(s)
        for (direction, sha, b) in [(UndoDirection.undo, before, "1\n"), (.redo, after, "theirs\n"), (.undo, before, "1\n")] {
            try await client.apply(entry, direction, in: s.repo)
            #expect(try head(s) == sha && s.git("branch", "--show-current") == "feat")
            #expect(read(s, "b.txt") == b && read(s, "a.txt") == "editing\n" && read(s, "new.txt") == "new\n")
        }
        #expect(try await client.stashes(in: s.repo).isEmpty)
        // 載せ直すものが無い
        _ = try await client.rebase(onto: main, in: s.repo)
        if case .upToDate = try await client.rebase(onto: main, in: s.repo) {} else { Issue.record("最新のはず") }
    }

    @Test func undoNeverLosesChanges() async throws {
        let s = try sandbox(conflicting: false)
        let entry = try entry(await client.rebase(onto: main, in: s.repo)), after = try head(s)
        // Rebase で変わったファイルを編集していたら、戻さない
        try s.write("b.txt", "editing\n")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try head(s) == after && read(s, "b.txt") == "editing\n")
        // コミットが増えていても、戻さない
        try s.commit("more")
        await #expect(throws: OperationError.self) { try await client.apply(entry, .undo, in: s.repo) }
        #expect(try log(s).hasPrefix("more\n"))
    }

    @Test func conflictIsResolvedAndContinued() async throws {
        // # で始まる行も、コメントとして消さない
        let s = try sandbox(message: "#12 fix\n\n# note\nbody")
        let before = try head(s)
        try s.write("a.txt", "editing\n")
        expectStopped(try await client.rebase(onto: main, in: s.repo))
        let state = try await state(s)
        #expect(state == OperationState(branch: "feat", step: 1, total: 2, subject: "#12 fix", onto: "main"))
        // 競合が残っている間は続けない
        await #expect(throws: OperationError.self) { try await client.continueRebase(state, in: s.repo) }
        let files = try await client.status(in: s.repo).files
        #expect(client.filesWithMarkers(files, in: s.repo) == ["b.txt"])
        // 解決済みにして、⌘Z で競合に戻し、やり直す
        let resolved = try #require(try await resolve(s))
        #expect(client.filesWithMarkers(files, in: s.repo).isEmpty)
        let half = try await self.state(s)
        #expect(half.resolved == 1 && half.isSamePlace(as: state))
        #expect(try await client.status(in: s.repo).conflictCount == 0)
        try await client.apply(resolved, .undo, in: s.repo)
        let undone = try await client.status(in: s.repo)
        #expect(undone.conflictCount == 1 && undone.operation?.resolved == 0 && read(s, "b.txt") == "both\n")
        try await client.apply(resolved, .redo, in: s.repo)
        let entry = try entry(await client.continueRebase(state, in: s.repo))
        #expect(try log(s) == "next\n#12 fix\ntheirs\nfirst")
        #expect(try s.git("log", "-1", "--format=%b", "HEAD~1").contains("# note\nbody"))
        #expect(read(s, "b.txt") == "both\n" && read(s, "a.txt") == "editing\n")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before && read(s, "b.txt") == "mine\n" && read(s, "a.txt") == "editing\n")
        // 終わったあとに、もう一度押しても何も起きない
        await #expect(throws: OperationError.self) { try await client.continueRebase(state, in: s.repo) }
    }

    @Test func continueNeedsEverythingStaged() async throws {
        let s = try sandbox()
        expectStopped(try await client.rebase(onto: main, in: s.repo))
        let state = try await state(s)
        _ = try await resolve(s)
        try s.write("a.txt", "extra\n")
        let error = await #expect(throws: OperationError.self) { try await client.continueRebase(state, in: s.repo) }
        #expect(error?.message.contains("a.txt") == true)
        #expect(try await client.status(in: s.repo).operation?.isSamePlace(as: state) == true)
        // 相手と同じ内容に直したら、空のコミットは作らない
        try s.git("checkout", "-q", "a.txt"); try s.write("b.txt", "theirs\n"); try s.git("add", "b.txt")
        _ = try entry(await client.continueRebase(state, in: s.repo))
        #expect(try log(s) == "next\ntheirs\nfirst")
    }

    @Test func skipLeavesTheCommitOutAndUndoBringsItBack() async throws {
        let s = try sandbox()
        let before = try head(s)
        expectStopped(try await client.rebase(onto: main, in: s.repo))
        let entry = try entry(await client.skipRebase(state(s), in: s.repo))
        #expect(try log(s) == "next\ntheirs\nfirst" && read(s, "b.txt") == "theirs\n")
        try await client.apply(entry, .undo, in: s.repo)
        #expect(try head(s) == before)
    }

    @Test func stopsAgainAtTheNextConflict() async throws {
        let s = try sandbox()
        try s.write("b.txt", "mine2\n"); try s.commit("mine2")
        expectStopped(try await client.rebase(onto: main, in: s.repo))
        let first = try await state(s)
        _ = try await resolve(s)
        expectStopped(try await client.continueRebase(first, in: s.repo))
        #expect(try await state(s) == OperationState(branch: "feat", step: 3, total: 3, subject: "mine2", onto: "main"))
        // 前の場所のつもりで押しても、進めない
        await #expect(throws: OperationError.self) { try await client.skipRebase(first, in: s.repo) }
        #expect(try await state(s).step == 3)
    }

    @Test func deletedFileIsResolvedAsDeletion() async throws {
        let s = try sandbox()
        try s.git("switch", "-q", "main"); try s.git("rm", "-q", "b.txt"); try s.commit("rm"); try s.git("switch", "-q", "feat")
        expectStopped(try await client.rebase(onto: main, in: s.repo))
        try FileManager.default.removeItem(atPath: s.repo + "/b.txt")
        _ = try await client.markResolved(client.status(in: s.repo).files, in: s.repo)
        #expect(try await client.status(in: s.repo).conflictCount == 0)
        _ = try entry(await client.continueRebase(state(s), in: s.repo))
        #expect(read(s, "b.txt") == nil)
    }

    @Test func otherBranchesStay() async throws {
        let s = try sandbox(conflicting: false)
        try s.git("config", "rebase.updateRefs", "true"); try s.git("branch", "middle", "HEAD~1")
        let middle = try s.git("rev-parse", "middle")
        _ = try entry(await client.rebase(onto: main, in: s.repo))
        #expect(try s.git("rev-parse", "middle") == middle)
        // ブランチにいないときと、途中のときは始めない
        try s.git("switch", "-q", "--detach")
        await #expect(throws: OperationError.self) { try await client.rebase(onto: main, in: s.repo) }
    }

    @Test func conflictingChangesStayInTheStash() async throws {
        let s = try sandbox(conflicting: false)
        try s.write("b.txt", "editing\n")
        guard case .changesConflicted(let entry) = try await client.rebase(onto: main, in: s.repo) else { Issue.record("競合するはず"); return }
        #expect(try await client.stashes(in: s.repo).count == 1)
        await #expect(throws: OperationError.self) { try await client.apply(#require(entry), .undo, in: s.repo) }
        #expect(try await client.status(in: s.repo).conflictCount == 1)
    }
}
