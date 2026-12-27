import Foundation
import Testing
@testable import TendrilCore

@Suite struct PullRequestTests {
    private func item(_ number: Int, _ branch: String, state: String = "OPEN", sha: String = "a", draft: Bool = false, fork: Bool = false,
                      url: String = "https://github.com/o/r/pull/1", extra: String = "") -> String {
        """
        {"number":\(number),"title":"T","url":"\(url)","state":"\(state)","isDraft":\(draft),"isCrossRepository":\(fork),
         "baseRefName":"main","headRefName":"\(branch)","headRefOid":"\(sha)"\(extra)}
        """
    }
    private func parse(_ items: String...) throws -> [PullRequest] {
        try #require(GitHubPullRequests.parse(Data("[\(items.joined(separator: ","))]".utf8)))
    }
    private func checks(_ json: String) throws -> PullRequest.Checks? {
        try parse(item(1, "x", extra: ",\"statusCheckRollup\":[\(json)]"))[0].checks
    }

    @Test func parsesStates() throws {
        let all = try parse(item(1, "a"), item(2, "b", draft: true), item(3, "c", state: "MERGED"), item(4, "d", state: "CLOSED"))
        #expect(all.map(\.state) == [.open, .draft, .merged, .closed])
        #expect(all[0].checks == nil && all[0].review == nil && !all[0].hasConflicts)
    }

    @Test func parsesReviewAndConflicts() throws {
        let pr = try parse(item(1, "a", extra: #","mergeable":"CONFLICTING","reviewDecision":"CHANGES_REQUESTED","statusCheckRollup":null"#))[0]
        #expect(pr.review == .changesRequested && pr.hasConflicts && pr.checks == nil)
        #expect(try parse(item(1, "a", extra: #","reviewDecision":"","mergeable":"UNKNOWN""#))[0].review == nil)
    }

    /// Fork の同じ名前のブランチと、github.com 以外の URL は使わない
    @Test func ignoresForksAndOtherHosts() throws {
        #expect(try parse(item(1, "main", fork: true), item(2, "x", url: "https://evil.example/1"), item(3, "x", url: "file:///etc")).isEmpty)
        #expect(GitHubPullRequests.parse(Data("not json".utf8)) == nil)
    }

    @Test func summarizesChecks() throws {
        let ok = #"{"__typename":"CheckRun","name":"t","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"}"#
        let running = #"{"__typename":"CheckRun","name":"u","workflowName":"CI","status":"IN_PROGRESS","conclusion":""}"#
        let failed = #"{"__typename":"StatusContext","context":"ext","state":"FAILURE"}"#
        let pending = #"{"__typename":"StatusContext","context":"ext","state":"PENDING"}"#
        #expect(try checks("") == nil)
        #expect(try checks(ok) == .passed)
        #expect(try checks([ok, running].joined(separator: ",")) == .running)
        #expect(try checks([ok, pending].joined(separator: ",")) == .running)
        #expect(try checks([ok, running, failed].joined(separator: ",")) == .failed)
    }

    /// 続けて push して中止された古い実行は、失敗に数えない
    @Test func ignoresReplacedRuns() throws {
        func run(_ conclusion: String, _ time: String) -> String {
            #"{"name":"t","workflowName":"CI","status":"COMPLETED","conclusion":"\#(conclusion)","startedAt":"\#(time)"}"#
        }
        #expect(try checks(run("CANCELLED", "2026-01-01T00:00:00Z") + "," + run("SUCCESS", "2026-01-01T00:01:00Z")) == .passed)
        #expect(try checks(run("CANCELLED", "2026-01-01T00:02:00Z") + "," + run("SUCCESS", "2026-01-01T00:01:00Z")) == .failed)
        #expect(try checks(run("FAILURE", "2026-01-01T00:00:00Z") + "," + run("SUCCESS", "2026-01-01T00:01:00Z")) == .failed)
    }

    @Test func findsByBranch() throws {
        let all = try parse(item(1, "x", state: "MERGED", sha: "old"), item(2, "x"), item(3, "x", state: "CLOSED", sha: "new"), item(4, "y", state: "MERGED", sha: "y1"))
        #expect(all.find(branch: "x", sha: "new")?.number == 2)
        #expect(all.find(branch: "y", sha: "y1")?.number == 4)
        // 同じ名前でも、先へ進んでいれば昔の PR は出さない
        #expect(all.find(branch: "y", sha: "y2") == nil)
        #expect(all.find(branch: "z", sha: "y1") == nil)
    }

    /// gh の代わりのスクリプトを使って、呼び出しから確かめる
    @Test func loadsWithGh() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tendril-gh-" + UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try FileManager.default.createDirectory(atPath: dir + "/repo", withIntermediateDirectories: true)
        let client = GitClient(executable: "/usr/bin/git")
        _ = try await client.runner.run(["init", "-q"], in: dir + "/repo")
        let github = GitHubPullRequests(client: client, gh: dir + "/gh")
        #expect(await github.load(in: dir + "/repo") == [])  // origin が無い
        _ = try await client.runner.run(["remote", "add", "origin", "git@github.com:o/r.git"], in: dir + "/repo")
        #expect(await github.load(in: dir + "/repo") == nil)  // gh が無い

        func install(_ script: String) throws {
            try "#!/bin/bash\n\(script)\n".write(toFile: dir + "/gh", atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir + "/gh")
        }
        try install("exit 4")  // ログインしていない
        #expect(await github.load(in: dir + "/repo") == nil)
        try install("""
        [[ "$*" == "pr list --repo github.com/o/r "* ]] || exit 1
        case "$*" in *"--state open"*) echo '[\(item(2, "x"))]';; *) echo '[\(item(2, "x")),\(item(1, "y", state: "MERGED"))]';; esac
        """)
        #expect(await github.load(in: dir + "/repo")?.map(\.number) == [2, 1])
    }

    @Test(arguments: [
        ("git@github.com:owner/repo.git", "https://github.com/owner/repo"), ("https://github.com/owner/repo", "https://github.com/owner/repo"),
        ("https://user:secret@example.com:8443/group/sub/repo.git/", "https://example.com:8443/group/sub/repo"),
        ("ssh://git@gitlab.example.com:2222/a/b.git", "https://gitlab.example.com/a/b"), ("http://git.example.com/a/b", "http://git.example.com/a/b"),
        ("/tmp/repo.git", nil), ("../repo.git", nil), ("file:///tmp/a.b/repo", nil), ("git@work:owner/repo.git", nil),
        ("javascript://example.com/x", nil), ("https://example.com/", nil), ("", nil),
    ] as [(String, String?)])
    func webPageOfRemote(_ remote: String, _ expected: String?) {
        #expect(Repository.webURL(fromRemote: remote)?.absoluteString == expected)
    }
}
