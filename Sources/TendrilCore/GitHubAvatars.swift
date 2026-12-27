import Foundation

/// コミット作者のアイコンの URL を GitHub から調べる。
/// メールアドレスは外部に送らない。GitHub に送るのは「どのリポジトリか」だけ。
public struct GitHubAvatars: Sendable {
    let client: GitClient
    let gh: String

    public init(client: GitClient, gh: String = GitHubPullRequests.defaultPath) {
        self.client = client
        self.gh = gh
    }

    /// origin が github.com なら "owner/repo" を返す
    public func repository(in worktree: String) async -> String? {
        guard let data = try? await client.runner.run(["remote", "get-url", "origin"], in: worktree) else { return nil }
        return Self.repository(fromRemote: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// コミット 100 件分の、メールアドレス（小文字）→ アイコンの URL
    public struct Page: Sendable {
        public let urls: [String: URL]
        /// 続きを取れるか。公開 API は 1 時間に 60 回までなので、最初の 100 件だけにする
        public let hasMore: Bool
    }

    /// 新しいコミットから順に 100 件ずつ調べる。失敗したら nil
    public func load(repository: String, page: Int) async -> Page? {
        let path = "repos/\(repository)/commits?per_page=\(Self.pageSize)&page=\(page)"
        // ログイン済みの gh があれば、非公開のリポジトリも読める
        if FileManager.default.isExecutableFile(atPath: gh),
           let data = try? await GitRunner.execute(gh, ["api", "--hostname", "github.com", path], in: NSHomeDirectory()),
           let (urls, count) = Self.parse(data) {
            return Page(urls: urls, hasMore: count == Self.pageSize)
        }
        guard page == 1, let url = URL(string: "https://api.github.com/" + path),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200, let (urls, _) = Self.parse(data) else { return nil }
        return Page(urls: urls, hasMore: false)
    }

    private static let pageSize = 100

    static func isAvatar(_ url: URL) -> Bool { url.scheme == "https" && url.host == "avatars.githubusercontent.com" }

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

    static func parse(_ data: Data) -> (urls: [String: URL], count: Int)? {
        struct Item: Decodable {
            struct Detail: Decodable { struct Author: Decodable { let email: String? }; let author: Author? }
            struct User: Decodable { let avatar_url: String? }
            let commit: Detail
            let author: User?
        }
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { return nil }
        var result: [String: URL] = [:]
        for item in items {
            guard let email = item.commit.author?.email, let text = item.author?.avatar_url,
                  let url = URL(string: text), isAvatar(url) else { continue }
            result[email.lowercased()] = url
        }
        return (result, items.count)
    }
}
