import Foundation

/// `gh` でログインしている GitHub のアカウント。表示に使うものだけを持つ
public struct GitHubAccount: Equatable, Sendable {
    public let login: String
    /// 表示名。決めていない人は login と同じ
    public let name: String
    public let avatar: URL?

    /// ログインしていないか、gh が無ければ nil。通信の失敗など、わからないときはエラー
    public static func load(gh: String) async throws -> GitHubAccount? {
        guard FileManager.default.isExecutableFile(atPath: gh) else { return nil }
        do {
            // メールアドレスなども返ってくるので、使うものだけに絞る
            let data = try await GitRunner.execute(gh, ["api", "user", "--hostname", "github.com", "--jq", "{login,name,avatar_url}"], in: NSHomeDirectory())
            return try parse(data)
        } catch let error as GitError where error.exitCode == 4 {
            return nil  // gh の「ログインが必要」
        }
    }

    static func parse(_ data: Data) throws -> GitHubAccount {
        struct User: Decodable { let login: String, name: String?, avatar_url: String? }
        let user = try JSONDecoder().decode(User.self, from: data)
        let name = user.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let avatar = user.avatar_url.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.host == "avatars.githubusercontent.com" ? $0 : nil }
        return GitHubAccount(login: user.login, name: name.isEmpty ? user.login : name, avatar: avatar)
    }
}
