/// ①②の一覧を矢印キーで動くときのルール。画面からは切り離してある。
public struct OutlineNavigator<ID: Hashable> {
    public enum Position: Hashable {
        case item(ID)
        /// 見出しやフォルダ
        case group(String)
    }
    public struct Node: Equatable {
        public let position: Position
        /// 属している見出しやフォルダ
        public let parent: String?
        /// 見出し・フォルダのときの開閉
        public let isOpen: Bool
        /// 開いている見出しは、↑↓ では飛ばす
        let isHeader: Bool

        public static func item(_ id: ID, parent: String? = nil) -> Node {
            Node(position: .item(id), parent: parent, isOpen: false, isHeader: false)
        }
        public static func header(_ key: String, isOpen: Bool) -> Node {
            Node(position: .group(key), parent: nil, isOpen: isOpen, isHeader: true)
        }
        /// 開いていても ↑↓ で止まる
        public static func folder(_ key: String, isOpen: Bool, parent: String? = nil) -> Node {
            Node(position: .group(key), parent: parent, isOpen: isOpen, isHeader: false)
        }
    }
    public enum Key: Sendable { case up, down, left, right, collapse }
    public enum Action: Equatable {
        case move(Position)
        case open(String)
        /// 閉じて、その行へ移る
        case close(String)
        case previousPane, nextPane
        case none
    }

    /// 表示中の行を上から順に並べたもの
    public let nodes: [Node]
    /// 左にペインがあるか。なければ ← で見出しまで戻る
    public let hasPreviousPane: Bool

    public init(nodes: [Node], hasPreviousPane: Bool) {
        self.nodes = nodes
        self.hasPreviousPane = hasPreviousPane
    }

    public func action(for key: Key, at position: Position?) -> Action {
        guard let index = nodes.firstIndex(where: { $0.position == position }) else {
            // 選択中の行が、閉じたフォルダの中などで見えていない
            switch key {
            case .up, .down: return nodes.first(where: canStop).map { .move($0.position) } ?? .none
            case .left: return hasPreviousPane ? .previousPane : .none
            case .right: return .nextPane
            case .collapse: return .none
            }
        }
        let node = nodes[index]
        switch key {
        case .down:
            return nodes[(index + 1)...].first(where: canStop).map { .move($0.position) } ?? .none
        case .up:
            return nodes[..<index].last(where: canStop).map { .move($0.position) } ?? .none
        case .right:
            guard case .group(let key) = node.position else { return .nextPane }
            if !node.isOpen { return .open(key) }
            return index + 1 < nodes.count && nodes[index + 1].parent == key ? .move(nodes[index + 1].position) : .none
        case .left:
            if case .group(let key) = node.position, node.isOpen { return .close(key) }
            if hasPreviousPane { return .previousPane }
            return node.parent.map { .move(.group($0)) } ?? .none
        case .collapse:
            if case .group(let key) = node.position, node.isOpen { return .close(key) }
            return node.parent.map { .close($0) } ?? .none
        }
    }

    private func canStop(_ node: Node) -> Bool { !(node.isHeader && node.isOpen) }
}
