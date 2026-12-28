import Foundation
import Testing
@testable import TendrilCore

@Suite struct FixupTests {
    let client = GitClient()

    /// origin/main の上に、feat のコミットが 3 つ（A・B・C）。それぞれ別のファイルを足す
    private func sandbox() throws -> Sandbox {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false",
                             "core.hooksPath": ".git/hooks", "core.autocrlf": "false"] { try s.git("config", key, value) }
        try s.write("base.txt", "1\n"); try s.commit("base")
        try s.git("init", "-q", "--bare", "-b", "main", s.root + "/remote.git"); try s.git("remote", "add", "origin", s.root + "/remote.git")
        try s.git("push", "-qu", "origin", "main"); try s.git("remote", "set-head", "origin", "main")
        try s.git("switch", "-qc", "feat")
        for name in ["A", "B", "C"] { try s.write(name + ".txt", "1\n"); try s.commit(name) }
        return s
    }
    private func read(_ s: Sandbox, _ path: String) -> String? {
        FileManager.default.contents(atPath: s.repo + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }
    private func log(_ s: Sandbox) throws -> [String] { try s.git("log", "--format=%s", "origin/main..HEAD").components(separatedBy: "\n") }
    private func head(_ s: Sandbox) throws -> String { try s.git("rev-parse", "HEAD") }
    private func targets(_ s: Sandbox) async throws -> CommitTargets { try await client.commitTargets(refs: client.refs(in: s.repo), in: s.repo) }
    private func plan(_ s: Sandbox) async throws -> FixupPlan? { try await client.fixupPlan(for: client.pushTarget(in: s.repo), in: s.repo) }
    @discardableResult
    private func fixup(_ s: Sandbox, _ subject: String, _ path: String, _ text: String) async throws -> UndoEntry {
        try s.write(path, text); try s.git("add", path)
        let target = try #require(try await targets(s).fixups.first { $0.subject == subject })
        return try #require(try await client.commitFixup(of: target, in: s.repo))
    }
    private func entry(_ result: OperationResult) throws -> UndoEntry {
        guard case .finished(let entry) = result else { throw OperationError("終わっていない：\(result)") }
        return try #require(entry)
    }

    @Test func onlyOwnCommitsCanBeFixed() async throws {
        let s = try sandbox()
        var found = try await targets(s)
        #expect(found.last?.subject == "C" && found.fixups.map(\.subject) == ["B", "A"])
        try await fixup(s, "A", "A.txt", "2\n")
        found = try await targets(s)
        #expect(found.last?.subject == "fixup! A" && found.fixups.map(\.subject) == ["C", "B", "A"])
        // main では、まだ push していないものだけ
        try s.git("switch", "-q", "main"); try s.write("m.txt", "1\n"); try s.commit("M1"); try s.write("m.txt", "2\n"); try s.commit("M2")
        #expect(try await targets(s).fixups.map(\.subject) == ["M1"])
        // マージより前のものには混ぜられない
        try s.git("merge", "-q", "--no-ff", "-m", "merge", "feat"); try s.write("m.txt", "3\n"); try s.commit("M3"); try s.write("m.txt", "4\n"); try s.commit("M4")
        #expect(try await targets(s).fixups.map(\.subject) == ["M3"])
        #expect(try await plan(s) == nil)
        let empty = try Sandbox()
        #expect(try await targets(empty) == CommitTargets())
    }

    @Test func integratesAndUndoes() async throws {
        let s = try sandbox(), original = try head(s)
        let first = try await fixup(s, "A", "A.txt", "2\n")
        try await client.apply(first, .undo, in: s.repo)
        #expect(try head(s) == original && s.git("diff", "--cached", "--name-only") == "A.txt")
        try await client.apply(first, .redo, in: s.repo)
        try await fixup(s, "B", "B.txt", "2\n"); try await fixup(s, "A", "A.txt", "3\n")
        // ほかの種類や、入れる先の無いものには触らない
        try s.write("x.txt", "1\n"); try s.commit("squash! A"); try s.write("y.txt", "1\n"); try s.commit("fixup! nothing")
        try s.write("C.txt", "editing\n"); try s.write("new.txt", "new\n")
        let before = try head(s), tree = try s.git("rev-parse", "HEAD^{tree}")

        let plan = try #require(try await plan(s))
        #expect(plan.count == 3 && !plan.rewritesPushed && !plan.isUpToDate)
        let done = try entry(await client.integrateFixups(plan, in: s.repo))
        #expect(try log(s) == ["fixup! nothing", "squash! A", "C", "B", "A"])
        #expect(try s.git("rev-parse", "HEAD^{tree}") == tree)
        #expect(try s.git("show", "HEAD~4:A.txt") == "3" && s.git("show", "HEAD~3:B.txt") == "2")
        #expect(read(s, "C.txt") == "editing\n" && read(s, "new.txt") == "new\n")
        #expect(try await self.plan(s) == nil)
        try await client.apply(done, .undo, in: s.repo)
        #expect(try head(s) == before && read(s, "C.txt") == "editing\n")
        // 計画のあとで先に進んでいたら、何もしない
        try s.git("commit", "-q", "--allow-empty", "-m", "later")
        await #expect(throws: OperationError.self) { _ = try await client.integrateFixups(plan, in: s.repo) }
    }

    @Test func sameSubjectsAreToldApart() async throws {
        let s = try sandbox()
        try s.write("D.txt", "1\n"); try s.commit("A"); let second = try head(s)
        try s.write("E.txt", "1\n"); try s.commit("E")
        try s.write("D.txt", "2\n"); try s.git("add", "D.txt")
        let target = try #require(try await targets(s).fixups.first { $0.sha == second })
        _ = try await client.commitFixup(of: target, in: s.repo)
        #expect(try log(s).first == "fixup! " + second)
        _ = try await client.integrateFixups(#require(try await plan(s)), in: s.repo)
        #expect(try log(s) == ["E", "A", "C", "B", "A"] && s.git("show", "HEAD~1:D.txt") == "2")
    }

    @Test func rootCommitAndEmptiedCommits() async throws {
        let s = try Sandbox()
        for (key, value) in ["user.name": "Test", "user.email": "test@example.com", "commit.gpgsign": "false"] { try s.git("config", key, value) }
        try s.write("a.txt", "1\n"); try s.commit("root"); try s.write("b.txt", "1\n"); try s.commit("b"); try s.write("c.txt", "1\n"); try s.commit("c")
        try await fixup(s, "root", "a.txt", "2\n")
        // b の変更を、すべて取り消す Fixup
        try s.git("rm", "-q", "b.txt")
        let b = try #require(try await targets(s).fixups.first { $0.subject == "b" })
        _ = try await client.commitFixup(of: b, in: s.repo)
        try await fixup(s, "b", "d.txt", "1\n")
        try s.git("rm", "-q", "c.txt")
        let c = try #require(try await targets(s).fixups.first { $0.subject == "c" })
        _ = try await client.commitFixup(of: c, in: s.repo)
        try s.git("remote", "add", "origin", s.root + "/none.git")
        let tree = try s.git("rev-parse", "HEAD^{tree}")
        _ = try entry(await client.integrateFixups(#require(try await plan(s)), in: s.repo))
        #expect(try s.git("rev-parse", "HEAD^{tree}") == tree && s.git("show", "HEAD:a.txt") == "2")
        // 空になっても、続く Fixup はほかのコミットに混ざらない
        #expect(try s.git("log", "--format=%s") == "c\nb\nroot" && s.git("show", "--format=", "--name-only", "HEAD~1") == "d.txt")
        #expect(try await client.status(in: s.repo).operation == nil)
    }

    @Test func pushedFixupsNeedForcePush() async throws {
        let s = try sandbox()
        let target = try await client.pushTarget(in: s.repo)
        _ = try await client.push(target, in: s.repo)
        // 入れる先が push 済みなら、フォースプッシュが要る
        try await fixup(s, "A", "A.txt", "2\n")
        #expect(try #require(try await plan(s)).rewritesPushed)
        // そのまま送って、リモートと差が無くなっても統合できる
        _ = try await client.push(client.pushTarget(in: s.repo), in: s.repo)
        let plan = try #require(try await plan(s)), pushed = try head(s)
        #expect(plan.isUpToDate && plan.rewritesPushed)
        _ = try await client.integrateFixups(plan, in: s.repo)
        guard case .forced(let push) = try await client.push(client.pushTarget(in: s.repo), force: true, in: s.repo) else { throw OperationError("フォースプッシュのはず") }
        #expect(try s.git("ls-remote", "origin", "refs/heads/feat").hasPrefix(head(s)))
        try await client.apply(push, .undo, in: s.repo)
        #expect(try s.git("ls-remote", "origin", "refs/heads/feat").hasPrefix(pushed))
        // 新しいコミットだけに混ぜるなら、ふつうのプッシュでよい
        try s.git("push", "-qf", "origin", "feat")
        try s.write("D.txt", "1\n"); try s.commit("D"); try s.write("E.txt", "1\n"); try s.commit("E"); try await fixup(s, "D", "D.txt", "2\n")
        #expect(try await self.plan(s)?.rewritesPushed == false)
    }

    @Test func conflictStopsAndContinues() async throws {
        let s = try sandbox()
        try s.write("A.txt", "2\n"); try s.commit("later")
        // later の変更を前提にした直しなので、A には そのまま入らない
        try s.write("D.txt", "1\n"); try s.commit("D")
        try await fixup(s, "A", "A.txt", "3\n")
        let before = try head(s), pushTarget = try await client.pushTarget(in: s.repo)
        guard case .stopped = try await client.integrateFixups(#require(try await plan(s)), in: s.repo) else { throw OperationError("止まるはず") }
        #expect(try await client.fixupPlan(for: pushTarget, in: s.repo) == nil)
        try s.write("X.txt", "x\n"); try s.git("add", "X.txt")
        await #expect(throws: OperationError.self) { _ = try await client.commitFixup(of: Commit(sha: before, parents: []), in: s.repo) }
        try s.git("rm", "-qf", "--cached", "X.txt")
        var result = OperationResult.stopped, count = 0
        while case .stopped = result, count < 5 {
            count += 1
            let status = try await client.status(in: s.repo), state = try #require(status.operation)
            try s.write("A.txt", count == 1 ? "1.5\n" : "3\n")
            _ = try await client.markResolved(status.files, in: s.repo)
            result = try await client.continueRebase(state, in: s.repo)
        }
        let done = try entry(result)
        #expect(try log(s) == ["D", "later", "C", "B", "A"] && read(s, "A.txt") == "3\n")
        try await client.apply(done, .undo, in: s.repo)
        #expect(try head(s) == before)
    }

    /// 競合をはさんでも、入れる先のメッセージ（# で始まる行も）は変わらない
    @Test(arguments: [(1, 1), (1, 2), (2, 2), (2, 3)], [false, true])
    func messageSurvivesConflicts(_ place: (conflict: Int, count: Int), skips: Bool) async throws {
        let s = try sandbox(), message = "Title\n\n# keep me\nbody"
        try s.write("T.txt", "1\n"); try s.git("add", "T.txt"); try s.git("commit", "-q", "--cleanup=verbatim", "-m", message)
        try s.write("T.txt", "2\n"); try s.commit("later")
        for i in 1...place.count { try await fixup(s, "Title", i == place.conflict ? "T.txt" : "f\(i).txt", "3\n") }
        let before = try head(s)
        var result = try await client.integrateFixups(#require(try await plan(s)), in: s.repo), stops = 0
        while case .stopped = result, stops < 5 {
            stops += 1
            let state = try #require(try await client.status(in: s.repo).operation)
            if skips { result = try await client.skipRebase(state, in: s.repo); continue }
            try s.write("T.txt", "r\(stops)\n")
            _ = try await client.markResolved(client.status(in: s.repo).files, in: s.repo)
            result = try await client.continueRebase(state, in: s.repo)
        }
        let done = try entry(result)
        #expect(try stops > 0 && log(s) == ["later", "Title", "C", "B", "A"])
        #expect(try s.git("log", "-1", "--format=%B", "HEAD~1").trimmingCharacters(in: .newlines) == message)
        #expect(try s.git("show", "HEAD~1:T.txt") == (skips ? "1" : "r1"))
        for i in 1...place.count where i != place.conflict { #expect(try s.git("show", "HEAD~1:f\(i).txt") == "3") }
        try await client.apply(done, .undo, in: s.repo)
        #expect(try head(s) == before)
    }
}
