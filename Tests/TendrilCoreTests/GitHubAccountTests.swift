import Foundation
import Testing
@testable import TendrilCore

@Suite struct GitHubAccountTests {
    private func parse(_ json: String) throws -> GitHubAccount { try GitHubAccount.parse(Data(json.utf8)) }

    @Test func parses() throws {
        let account = try parse(#"{"login":"octocat","name":"The Octocat","avatar_url":"https://avatars.githubusercontent.com/u/1?v=4"}"#)
        #expect(account.login == "octocat" && account.name == "The Octocat")
        #expect(account.avatar?.absoluteString == "https://avatars.githubusercontent.com/u/1?v=4")
    }

    /// 表示名を決めていない人は login を出す。GitHub 以外の画像は読み込まない
    @Test func fallsBack() throws {
        #expect(try parse(#"{"login":"octocat","name":null,"avatar_url":null}"#) == GitHubAccount(login: "octocat", name: "octocat", avatar: nil))
        #expect(try parse(#"{"login":"octocat","name":" ","avatar_url":"https://evil.example/a.png"}"#) == GitHubAccount(login: "octocat", name: "octocat", avatar: nil))
        #expect(throws: (any Error).self) { try parse("{}") }
    }

    /// ログインしていないことと、通信の失敗を区別する
    @Test func loadsWithGh() async throws {
        let gh = FileManager.default.temporaryDirectory.appendingPathComponent("tendril-gh-" + UUID().uuidString).path
        defer { try? FileManager.default.removeItem(atPath: gh) }
        #expect(try await GitHubAccount.load(gh: gh) == nil)  // gh が無い
        func install(_ script: String) throws {
            try "#!/bin/bash\n\(script)\n".write(toFile: gh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh)
        }
        try install("exit 4")
        #expect(try await GitHubAccount.load(gh: gh) == nil)
        try install("exit 1")
        await #expect(throws: GitError.self) { try await GitHubAccount.load(gh: gh) }
        try install(#"[[ "$1 $2" == "api user" ]] || exit 1; echo '{"login":"octocat","name":"Octo"}'"#)
        #expect(try await GitHubAccount.load(gh: gh)?.name == "Octo")
    }
}
