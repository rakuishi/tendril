import CryptoKit
import Foundation

/// 一度取ったアイコンを、次の起動ですぐ出せるように取っておく場所。
/// メールアドレスはそのまま書かず、ハッシュ（元に戻せない値）にする。
public struct AvatarCache: Sendable {
    let directory: URL
    /// これより古い画像は、出しながら取り直す
    static let lifetime: TimeInterval = 24 * 60 * 60

    public init(directory: URL) { self.directory = directory }

    public static func key(_ text: String) -> String {
        SHA256.hash(data: Data(text.lowercased().utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private var list: URL { directory.appendingPathComponent("urls.json") }
    private func file(_ url: URL) -> URL { directory.appendingPathComponent(Self.key(url.absoluteString)) }

    /// メールアドレスのハッシュ → アイコンの URL
    public func urls() -> [String: URL] {
        guard let data = try? Data(contentsOf: list), let saved = try? JSONDecoder().decode([String: URL].self, from: data) else { return [:] }
        return saved.filter { GitHubAvatars.isAvatar($0.value) }
    }

    public func save(_ urls: [String: URL]) {
        guard let data = try? JSONEncoder().encode(urls) else { return }
        write(data, to: list)
    }

    public func image(for url: URL, now: Date = .now) -> (data: Data, isStale: Bool)? {
        let file = file(url)
        guard let data = try? Data(contentsOf: file) else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        return (data, date.map { now.timeIntervalSince($0) > Self.lifetime } ?? true)
    }

    public func store(_ image: Data, for url: URL) { write(image, to: file(url)) }

    /// 書けなくても、次の起動で取り直すだけなので知らせない
    private func write(_ data: Data, to file: URL) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
