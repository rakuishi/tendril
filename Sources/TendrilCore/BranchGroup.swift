/// ブランチ一覧を、最初の `/` の前でフォルダ風にまとめたもの。
public enum BranchGroup: Identifiable, Equatable, Sendable {
    public struct Item: Identifiable, Equatable, Sendable {
        public let branch: Branch
        /// フォルダ名を除いた表示名
        public let title: String
        public var id: String { branch.refName }
    }
    case single(Item)
    case folder(name: String, items: [Item])

    public var id: String {
        switch self {
        case .single(let item): item.id
        case .folder(let name, _): "folder:" + name
        }
    }

    /// 同じフォルダのブランチが 2 本以上あるときだけまとめる。階層は 1 段だけ。
    /// `/` の無いブランチ（main など）を先に、`/` 付きをその後に並べる。それぞれの中では元の順を保つ。
    /// first（デフォルトブランチ）は、フォルダに入れずに一番上に置く。
    /// removing には、リモート名（"origin/"）のように表示しない先頭部分を渡す。
    public static func groups(_ branches: [Branch], removing prefix: String = "", first: String? = nil) -> [BranchGroup] {
        let all = branches.map { Item(branch: $0, title: $0.name.removingPrefix(prefix)) }
        let top = all.filter { $0.title == first }, rest = all.filter { $0.title != first }
        let items = rest.filter { !$0.title.contains("/") } + rest.filter { $0.title.contains("/") }
        func folder(_ item: Item) -> String? {
            item.title.firstIndex(of: "/").map { String(item.title[..<$0]) }
        }
        let members = Dictionary(grouping: items.filter { folder($0) != nil }) { folder($0)! }
        var done: Set<String> = []
        return top.map { .single($0) } + items.compactMap { item in
            guard let name = folder(item), let all = members[name], all.count > 1 else { return .single(item) }
            guard done.insert(name).inserted else { return nil }
            return .folder(name: name, items: all.map {
                Item(branch: $0.branch, title: $0.title.removingPrefix(name + "/"))
            })
        }
    }
}
