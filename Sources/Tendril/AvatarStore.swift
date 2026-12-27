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
        guard let base = urls[email.lowercased()] ?? GitHubAvatars.url(forNoreply: email) else { return nil }
        return image(at: base)
    }

    func image(at base: URL) -> NSImage? {
        guard isEnabled else { return nil }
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

// MARK: 描画

extension AvatarStore {
    private static let colors: [NSColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemPink, .systemTeal]

    /// 丸いアバター。③の行と④の見出しで使う
    func draw(_ commit: Commit, in rect: NSRect) {
        drawContent(commit, in: rect)
        // 背景に近い色や透明な部分のある画像でも、丸く見えるようにする
        NSColor.labelColor.withAlphaComponent(0.2).setStroke()
        NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }

    private func drawContent(_ commit: Commit, in rect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(ovalIn: rect).addClip()
        if let image = image(for: commit.email) {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        // 同じ人はいつも同じ色になるよう、メールアドレスから色を決める
        let seed = commit.email.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        // 背景に少しなじませる。半透明にすると、④で重ねて描かれたときに濃くなる
        let color = Self.colors[seed % Self.colors.count]
        (color.blended(withFraction: 0.25, of: .textBackgroundColor) ?? color).setFill()
        rect.fill()
        let initial = commit.author.prefix(1).uppercased() as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: rect.height * 0.55, weight: .semibold), .foregroundColor: NSColor.white]
        let size = initial.size(withAttributes: attributes)
        initial.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }
}
