/// 履歴の横に描く線の配置。
public struct GraphRow: Hashable, Sendable {
    public struct Segment: Hashable, Sendable {
        public let from: Int
        public let to: Int
    }
    public var lane = 0
    /// 行の上端の from から、行の中央の to への線
    public var top: [Segment] = []
    /// 行の中央の from から、行の下端の to への線
    public var bottom: [Segment] = []
    public var width = 1
    public init() {}
}

public enum CommitGraph {
    /// firstParentOnly は、最初の親だけをたどった履歴（スタッシュ）で使う
    public static func layout(_ commits: [Commit], firstParentOnly: Bool = false) -> [GraphRow] {
        var lanes: [String?] = []  // 各レーンが次に待っているコミット
        func freeLane() -> Int {
            if let i = lanes.firstIndex(where: { $0 == nil }) { return i }
            lanes.append(nil)
            return lanes.count - 1
        }
        return commits.map { commit in
            var row = GraphRow()
            let before = lanes
            row.lane = lanes.firstIndex(of: commit.sha) ?? freeLane()
            for (i, sha) in before.enumerated() where sha != nil {
                row.top.append(.init(from: i, to: sha == commit.sha ? row.lane : i))
            }
            for i in lanes.indices where lanes[i] == commit.sha { lanes[i] = nil }
            for (i, sha) in lanes.enumerated() where sha != nil {
                row.bottom.append(.init(from: i, to: i))
            }
            for (n, parent) in commit.parents.prefix(firstParentOnly ? 1 : .max).enumerated() {
                let target: Int
                if let existing = lanes.firstIndex(of: parent) {
                    target = existing
                } else {
                    target = n == 0 ? row.lane : freeLane()
                    lanes[target] = parent
                }
                row.bottom.append(.init(from: row.lane, to: target))
            }
            row.width = max(before.count, lanes.count, row.lane + 1)
            while let last = lanes.last, last == nil { lanes.removeLast() }
            return row
        }
    }
}
