import Foundation

/// ルートフォルダの下から Git リポジトリを探す。
public struct RepositoryScanner: Sendable {
    let client: GitClient
    static let ignoredNames: Set<String> = ["node_modules", "Pods", "vendor", "build", "DerivedData"]

    public init(client: GitClient) { self.client = client }

    public struct Result: Sendable {
        public var repositories: [Repository] = []
        /// 読み取れなかったフォルダと理由
        public var failures: [String] = []
    }

    public func scan(roots: [String], depth: Int) async -> Result {
        let candidates = Set(roots.flatMap { Self.candidates(under: $0, depth: depth) })
        var result = Result()
        var found: [String: Repository] = [:]
        await withTaskGroup(of: (Repository?, String?).self) { group in
            for path in candidates {
                group.addTask {
                    do { return (try await client.repository(at: path), nil) }
                    catch { return (nil, "\((path as NSString).lastPathComponent): \(error.localizedDescription)") }
                }
            }
            for await (repository, failure) in group {
                // Worktree から見つけても親リポジトリは同じなので、ここで 1 つにまとまる
                if let repository, !repository.worktrees.isEmpty { found[repository.path] = repository }
                if let failure { result.failures.append(failure) }
            }
        }
        result.repositories = found.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        result.failures.sort()
        return result
    }

    /// `.git` を持つフォルダを返す。見つけたリポジトリの中は探さない。
    static func candidates(under root: String, depth: Int) -> [String] {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/.git") { return [root] }
        guard depth > 0 else { return [] }
        let url = URL(fileURLWithPath: root, isDirectory: true)
        let children = (try? fm.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        return children.flatMap { child -> [String] in
            let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true,
                  !ignoredNames.contains(child.lastPathComponent) else { return [] }
            return candidates(under: child.path, depth: depth - 1)
        }
    }
}
