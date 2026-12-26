import Foundation

/// コミット作者のアイコンの URL を GitHub から調べる。
/// メールアドレスは外部に送らない。GitHub に送るのは「どのリポジトリか」だけ。
public struct GitHubAvatars: Sendable {
    let client: GitClient

    public init(client: GitClient) { self.client = client }

    /// origin が github.com なら "owner/repo" を返す
    public func repository(in worktree: String) async -> String? {
        guard let data = try? await client.runner.run(["remote", "get-url", "origin"], in: worktree) else { return nil }
        return Self.repository(fromRemote: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// 最近のコミット 100 件から、メールアドレス（小文字）→ アイコンの URL を作る
    public func load(repository: String) async -> [String: URL] {
        let path = "repos/\(repository)/commits?per_page=100"
        // ログイン済みの gh があれば、非公開のリポジトリも読める
        for gh in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"] where FileManager.default.isExecutableFile(atPath: gh) {
            if let data = try? await GitRunner.execute(gh, ["api", path], in: NSHomeDirectory()) { return Self.parse(data) }
        }
        guard let url = URL(string: "https://api.github.com/" + path),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [:] }
        return Self.parse(data)
    }

    static func repository(fromRemote remote: String) -> String? {
        for prefix in ["git@github.com:", "https://github.com/", "ssh://git@github.com/"] where remote.hasPrefix(prefix) {
            var parts = remote.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 else { return nil }
            if parts[1].hasSuffix(".git") { parts[1].removeLast(4) }
            let isValid = parts.allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && $0.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil
            }
            return isValid ? parts.joined(separator: "/") : nil
        }
        return nil
    }

    /// GitHub の非公開用アドレスには利用者の番号が入っているので、問い合わせずに URL がわかる
    public static func url(forNoreply email: String) -> URL? {
        guard email.hasSuffix("@users.noreply.github.com"), let id = email.split(separator: "+").first,
              Int(id) != nil else { return nil }
        return URL(string: "https://avatars.githubusercontent.com/u/\(id)")
    }

    static func parse(_ data: Data) -> [String: URL] {
        struct Item: Decodable {
            struct Detail: Decodable { struct Author: Decodable { let email: String? }; let author: Author? }
            struct User: Decodable { let avatar_url: String? }
            let commit: Detail
            let author: User?
        }
        var result: [String: URL] = [:]
        for item in (try? JSONDecoder().decode([Item].self, from: data)) ?? [] {
            guard let email = item.commit.author?.email, let text = item.author?.avatar_url,
                  let url = URL(string: text), url.scheme == "https", url.host == "avatars.githubusercontent.com" else { continue }
            result[email.lowercased()] = url
        }
        return result
    }
}
