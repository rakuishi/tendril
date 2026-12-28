/// 履歴の横に描く線の配置。
public struct GraphRow: Hashable, Sendable {
    public struct Segment: Hashable, Sendable {
        public let from: Int
        public let to: Int
        /// layout の marked のコミットから出ている線
        public var isMarked = false
    }
    public var lane = 0
    public var isMarked = false
    /// 行の上端の from から、行の中央の to への線
    public var top: [Segment] = []
    /// 行の中央の from から、行の下端の to への線
    public var bottom: [Segment] = []
    public var width = 1
    public init() {}

    /// 印の付いた枝が、この行と次の行の間で、印のない線に合流するところ
    public struct Merge: Hashable, Sendable {
        public let from: Int
        public let to: Int
        /// 次の行の上端での位置。合流の線を描くときは、ここから下の線を省く
        public let via: Int
    }

    public func merges(into next: GraphRow) -> [Merge] {
        bottom.compactMap { s in
            guard s.isMarked, let t = next.top.first(where: { $0.from == s.to }) else { return nil }
            let ends = t.isMarked ? !next.isMarked && t.to == next.lane : s.from != s.to
            return ends ? Merge(from: s.from, to: t.to, via: s.to) : nil
        }
    }

    /// 次の行との境目で、線が通っている幅（レーンの数）。行の途中でだけ広がる分は含めない
    public func boundaryWidth(before next: GraphRow?) -> Int {
        guard let next else { return width }
        // 合流の線は、2 つの行の中央どうしを結ぶので、境目ではその真ん中を通る
        let lanes = bottom.map(\.to) + merges(into: next).map { ($0.from + $0.to + 1) / 2 }
        return (lanes.max() ?? 0) + 1
    }
}

public enum CommitGraph {
    /// firstParentOnly は、最初の親だけをたどった履歴（スタッシュ）で使う。
    /// leading を渡すと、もっと新しい別の枝があっても、そのコミットの線を左端に置く。
    /// marked のコミットと、そこから出る線には印を付ける（色を変えるため）
    public static func layout(_ commits: [Commit], firstParentOnly: Bool = false, leading: String? = nil,
                              marked: Set<String> = []) -> [GraphRow] {
        var lanes: [String?] = leading.map { [$0] } ?? []  // 各レーンが次に待っているコミット
        var marks = lanes.map { _ in false }  // 各レーンの線に印が付いているか
        var reserved = leading  // 場所を取ってあるだけで、まだ線がつながっていないもの
        func freeLane() -> Int {
            if let i = lanes.firstIndex(where: { $0 == nil }) { return i }
            lanes.append(nil)
            marks.append(false)
            return lanes.count - 1
        }
        return commits.map { commit in
            var row = GraphRow()
            let before = lanes
            let isMarked = marked.contains(commit.sha)
            row.isMarked = isMarked
            row.lane = lanes.firstIndex(of: commit.sha) ?? freeLane()
            for (i, sha) in before.enumerated() where sha != nil && sha != reserved {
                row.top.append(.init(from: i, to: sha == commit.sha ? row.lane : i, isMarked: marks[i]))
            }
            for i in lanes.indices where lanes[i] == commit.sha { lanes[i] = nil }
            if commit.sha == reserved { reserved = nil }
            for (i, sha) in lanes.enumerated() where sha != nil && sha != reserved {
                row.bottom.append(.init(from: i, to: i, isMarked: marks[i]))
            }
            for (n, parent) in commit.parents.prefix(firstParentOnly ? 1 : .max).enumerated() {
                let target: Int
                if leading != nil, n == 0, row.lane == 0 {
                    // 左端の線は曲げず、ほかの枝のほうを親のところで合流させる
                    target = 0
                    lanes[0] = parent
                    marks[0] = isMarked
                } else if let existing = lanes.firstIndex(of: parent) {
                    target = existing
                    if parent == reserved {
                        reserved = nil
                        marks[existing] = isMarked
                    }
                } else {
                    target = n == 0 ? row.lane : freeLane()
                    lanes[target] = parent
                    marks[target] = isMarked
                }
                row.bottom.append(.init(from: row.lane, to: target, isMarked: isMarked))
            }
            row.width = max(before.count, lanes.count, row.lane + 1)
            while let last = lanes.last, last == nil { lanes.removeLast(); marks.removeLast() }
            return row
        }
    }
}
