import AppKit
import Observation
import TendrilCore

/// コミット作者のアイコン。取れないときは名前の頭文字で代用する。
@MainActor @Observable
final class AvatarStore {
    static let shared = AvatarStore()

    var isEnabled = UserDefaults.standard.object(forKey: "githubAvatars") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "githubAvatars")
            version += 1
        }
    }
    /// 新しいアイコンが届くたびに増える（再描画のきっかけ）
    private(set) var version = 0

    @ObservationIgnored private var urls: [String: URL] = [:]
    @ObservationIgnored private var images: [URL: NSImage] = [:]
    @ObservationIgnored private var requested: Set<URL> = []
    @ObservationIgnored private var loadedRepositories: Set<String> = []

    /// リポジトリごとに 1 回だけ、GitHub に問い合わせる
    func load(worktree: String, client: GitClient) {
        guard isEnabled else { return }
        Task {
            let github = GitHubAvatars(client: client)
            guard let repository = await github.repository(in: worktree),
                  loadedRepositories.insert(repository).inserted else { return }
            let found = await github.load(repository: repository)
            guard !found.isEmpty else { return }
            urls.merge(found) { $1 }
            version += 1
        }
    }

    func image(for email: String) -> NSImage? {
        guard isEnabled, let base = urls[email.lowercased()] ?? GitHubAvatars.url(forNoreply: email) else { return nil }
        if let image = images[base] { return image }
        if requested.insert(base).inserted { download(base) }
        return nil
    }

    private func download(_ base: URL) {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        components?.queryItems = items + [URLQueryItem(name: "s", value: "64")]
        guard let url = components?.url else { return }
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = NSImage(data: data) else { return }
            images[base] = image
            version += 1
        }
    }
}
