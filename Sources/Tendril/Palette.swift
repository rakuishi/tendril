import SwiftUI

/// アプリで使う色。すべて Apple のシステムカラーから選ぶ（ライトとダークは macOS が切り替える）
enum Palette {
    static let added = NSColor.systemGreen
    static let removed = NSColor.systemRed
    static let modified = NSColor.systemBlue
    static let renamed = NSColor.systemPurple
    static let untracked = NSColor.systemGray

    /// 履歴の線。先頭が手元のブランチで、続きは枝が増えたときに使う。
    /// 2 本目は、上流にだけあるコミットの線（ティール）と見分けやすい色にする
    static let branches: [NSColor] = [.systemBlue, .systemIndigo, .systemTeal, .systemGreen]
    /// 上流にだけあるコミットの線。リモートのラベルと同じ色
    static let remoteBranch = NSColor.systemTeal

    /// HEAD のラベルの背景。同じ色のほかのブランチより濃くする
    static let headOpacity = 0.38

    /// 差分の行の背景
    static let addedBackground = NSColor.systemGreen.withAlphaComponent(0.15)
    static let removedBackground = NSColor.systemRed.withAlphaComponent(0.15)
    /// 行の中で変わった部分。行の背景に重ねる
    static let addedText = NSColor.systemGreen.withAlphaComponent(0.25)
    static let removedText = NSColor.systemRed.withAlphaComponent(0.25)
}
