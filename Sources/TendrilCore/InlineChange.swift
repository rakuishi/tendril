import Foundation

/// 書き換えた行の中で、実際に変わった部分を求める
public enum InlineChange {
    /// lines の index 番目の行の、変わった範囲。続いた削除と追加の行を、上から順に 1 行ずつ対応させて比べる。
    /// 相手の行が無いときや、似ていない行のときは nil（行全体の色だけで足りる）
    public static func range(at index: Int, line: (Int) -> DiffLine?) -> NSRange? {
        guard let current = line(index), current.kind == .added || current.kind == .removed else { return nil }
        // 大きな書き換えでは、対応を探すだけで重くなるのでやめる
        let limit = 200
        func count(from start: Int, step: Int, _ kind: DiffLine.Kind) -> Int {
            var n = 0
            while n <= limit, line(start + n * step)?.kind == kind { n += 1 }
            return n
        }
        let other: Int
        if current.kind == .removed {
            let above = count(from: index - 1, step: -1, .removed)
            let below = count(from: index + 1, step: 1, .removed)
            other = index + below + 1 + above
            guard max(above, below) <= limit, count(from: index + below + 1, step: 1, .added) > above else { return nil }
        } else {
            let above = count(from: index - 1, step: -1, .added)
            let removed = count(from: index - above - 1, step: -1, .removed)
            other = index - above - removed + above
            guard max(above, removed) <= limit, above < removed else { return nil }
        }
        return line(other).flatMap { range(in: current.text, comparedTo: $0.text) }
    }

    /// 前後の共通部分を除いた残り
    static func range(in text: String, comparedTo other: String) -> NSRange? {
        guard text != other, text.utf8.count <= 2000, other.utf8.count <= 2000 else { return nil }
        let a = Array(text), b = Array(other), shorter = min(a.count, b.count)
        var prefix = 0
        while prefix < shorter, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < shorter - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        // 字下げだけが同じ行は、似ているとみなさない
        let common = (a[..<prefix] + a[(a.count - suffix)...]).count { !$0.isWhitespace }
        let longer = max(a.count { !$0.isWhitespace }, b.count { !$0.isWhitespace })
        guard common * 3 >= longer, prefix + suffix < a.count else { return nil }
        let start = String(a[..<prefix]).utf16.count
        return NSRange(location: start, length: String(a[prefix..<(a.count - suffix)]).utf16.count)
    }
}
