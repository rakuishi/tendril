import AppKit
import Observation
import TendrilCore

/// コミット作者のアイコン。取れないときは名前の頭文字で代用する。
@MainActor @Observable
final class AvatarStore {
    static let shared = AvatarStore()

    var isEnabled = UserDefaults.standard.object(forKey: "githubAvatars") == nil || UserDefaults.standard.bool(forKey: "githubAvatars") {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "githubAvatars")
            version += 1
            AppModel.shared.loadAvatars()
        }
    }
    /// 新しいアイコンが届くたびに増える（再描画のきっかけ）
    private(set) var version = 0

    /// リポジトリごとに、どこまで調べたか
    private struct Progress {
        var pages = 0
        var hasMore = true
        var isLoading = false
        var startedAt: ContinuousClock.Instant?
        var retryAt: ContinuousClock.Instant?
    }

    @ObservationIgnored private let cache = AvatarCache(directory: URL.cachesDirectory
        .appendingPathComponent(Bundle.main.bundleIdentifier ?? "Tendril").appendingPathComponent("Avatars"))
    /// メールアドレスのハッシュ → アイコンの URL
    @ObservationIgnored private lazy var urls = cache.urls()
    @ObservationIgnored private var keys: [String: String] = [:]
    @ObservationIgnored private var images: [URL: NSImage] = [:]
    /// 取りに行った画像と、失敗したときに次に試せる時刻
    @ObservationIgnored private var requested: [URL: ContinuousClock.Instant?] = [:]
    @ObservationIgnored private var progress: [String: Progress] = [:]
    @ObservationIgnored private var isUpdateScheduled = false

    /// コミットの作者のアイコンを調べる。わからない作者がいる間は、古いコミットへさかのぼる
    func load(worktree: String, github: GitHubAvatars, retriesNow: Bool, authors: @escaping @MainActor () -> Set<String>) {
        guard isEnabled else { return }
        Task {
            guard let repository = await github.repository(in: worktree) else { return }
            var state = progress[repository] ?? Progress()
            if state.isLoading { return }
            if !retriesNow, let retryAt = state.retryAt, .now < retryAt { return }
            // 新しい作者が増えていることがあるので、1 時間たったら最初から調べ直す
            if let startedAt = state.startedAt, .now - startedAt > .seconds(3600) { state = Progress() }
            state.isLoading = true
            state.retryAt = nil
            state.startedAt = state.startedAt ?? .now
            progress[repository] = state
            while state.pages == 0 || state.hasMore && state.pages < 5 && authors().contains(where: { url(for: $0) == nil }) {
                guard let page = await github.load(repository: repository, page: state.pages + 1) else {
                    state.retryAt = .now + .seconds(60)
                    break
                }
                state.pages += 1
                state.hasMore = page.hasMore
                merge(page.urls)
            }
            state.isLoading = false
            progress[repository] = state
        }
    }

    private func merge(_ found: [String: URL]) {
        let new = Dictionary(found.map { (key($0.key), $0.value) }) { $1 }.filter { urls[$0.key] != $0.value }
        guard !new.isEmpty else { return }
        urls.merge(new) { $1 }
        let all = urls, cache = cache
        Task.detached(priority: .utility) { cache.save(all) }
        scheduleUpdate()
    }

    private func key(_ email: String) -> String {
        if let key = keys[email] { return key }
        let key = AvatarCache.key(email)
        keys[email] = key
        return key
    }

    private func url(for email: String) -> URL? { urls[key(email)] ?? GitHubAvatars.url(forNoreply: email) }

    func image(for email: String) -> NSImage? {
        guard let url = url(for: email) else { return nil }
        return image(at: url)
    }

    func image(at base: URL) -> NSImage? {
        guard isEnabled else { return nil }
        if let request = requested[base] {
            if let retryAt = request, .now >= retryAt { download(base) }
            return images[base]
        }
        // 前に取ったものがあれば、まずそれを出す
        if let saved = cache.image(for: base), let image = NSImage(data: saved.data) {
            images[base] = image
            if saved.isStale { download(base) } else { requested[base] = .some(nil) }
        } else {
            download(base)
        }
        return images[base]
    }

    private func download(_ base: URL) {
        requested[base] = .some(nil)
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        components?.queryItems = items + [URLQueryItem(name: "s", value: "64")]
        guard let url = components?.url else { return }
        let cache = cache
        Task {
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) else {
                requested[base] = .now + .seconds(60)
                return
            }
            images[base] = image
            scheduleUpdate()
            Task.detached(priority: .utility) { cache.store(data, for: base) }
        }
    }

    /// 続けて届いた画像は、まとめて 1 回だけ描き直す
    private func scheduleUpdate() {
        guard !isUpdateScheduled else { return }
        isUpdateScheduled = true
        Task {
            try? await Task.sleep(for: .milliseconds(50))
            isUpdateScheduled = false
            version += 1
        }
    }
}

extension AppModel {
    /// 今見ている作業場所の、コミットの作者のアイコンを調べる
    func loadAvatars(retriesNow: Bool = false) {
        guard let path = worktreePath else { return }
        AvatarStore.shared.load(worktree: path, github: GitHubAvatars(client: client, gh: ghPath), retriesNow: retriesNow) { [self] in
            worktreePath == path ? Set(commits.map(\.email)) : []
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
