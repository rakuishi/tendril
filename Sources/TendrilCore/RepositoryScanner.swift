import Foundation

/// ルートフォルダのすぐ下から Git リポジトリを探す。
public struct RepositoryScanner: Sendable {
    let client: GitClient

    public init(client: GitClient) { self.client = client }

    public struct Result: Sendable {
        public var repositories: [Repository] = []
        /// 読み取れなかったフォルダと理由
        public var failures: [String] = []
    }

    public func scan(root: String) async -> Result {
        var result = Result()
        var found: [String: Repository] = [:]
        await withTaskGroup(of: (Repository?, String?).self) { group in
            for path in Self.candidates(under: root) {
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

    /// ルートフォルダのすぐ下で、`.git` を持つフォルダを返す。ルートフォルダ自体がリポジトリなら、それだけを返す
    static func candidates(under root: String) -> [String] {
        let fm = FileManager.default
        func isRepository(_ path: String) -> Bool { fm.fileExists(atPath: path + "/.git") }
        if isRepository(root) { return [root] }
        let children = (try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: root, isDirectory: true), includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])) ?? []
        return children.filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true }.map(\.path).filter(isRepository)
    }
}
