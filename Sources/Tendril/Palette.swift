import SwiftUI
import TendrilCore

/// アプリで使う色。コードの色分けのほかは、すべて Apple のシステムカラーから選ぶ（ライトとダークは macOS が切り替える）
enum Palette {
    /// 選択中の行の青。macOS 標準の一覧と同じ色で、今いるブランチの塗りとドロップ先の枠にも使う
    static let selection = NSColor.selectedContentBackgroundColor

    /// お知らせの帯。後ろの画面に溶け込まず、反転ほど強くもない、一段違うグレー
    static let toast = NSColor.unemphasizedSelectedContentBackgroundColor

    static let added = NSColor.systemGreen
    static let removed = NSColor.systemRed
    static let modified = NSColor.systemBlue
    static let renamed = NSColor.systemPurple
    static let untracked = NSColor.systemGray

    /// 履歴の線。先頭が手元のブランチで、続きは枝が増えたときに使う。
    /// 5 本目までは寒色。ティールは上流にだけあるコミットの線、赤は削除や失敗、黄はタグに使うので入れない。
    /// ミントはティールと近いので、出番の少ない後ろのほうに置く
    static let branches: [NSColor] = [.systemBlue, .systemIndigo, .systemGreen, .systemPurple,
                                      .systemMint, .systemOrange, .systemPink, .systemBrown]
    /// 上流にだけあるコミットの線。リモートのラベルと同じ色
    static let remoteBranch = NSColor.systemTeal

    /// 履歴のラベル。HEAD だけを塗り、ほかは点の色に使う
    static func label(_ kind: RefLabel.Kind) -> NSColor {
        switch kind {
        case .head: selection
        case .local: .systemBlue
        case .remote: .systemTeal
        case .tag: .systemYellow
        }
    }
    /// HEAD の塗りの上の文字
    static let headText = NSColor.white

    /// CI の結果
    static func checks(_ checks: PullRequest.Checks) -> NSColor {
        switch checks {
        case .passed: .systemGreen
        case .failed: .systemRed
        case .running: .systemOrange
        }
    }

    /// 差分の行の背景
    static let addedBackground = NSColor.systemGreen.withAlphaComponent(0.15)
    static let removedBackground = NSColor.systemRed.withAlphaComponent(0.15)
    /// 行の中で変わった部分。行の背景に重ねる
    static let addedText = NSColor.systemGreen.withAlphaComponent(0.25)
    static let removedText = NSColor.systemRed.withAlphaComponent(0.25)

    /// コードの色分け。システムカラーは、ライトの淡い緑と赤の上では薄いので、GitHub の配色に合わせる
    static func syntax(_ kind: Syntax.Kind) -> NSColor { syntaxColors[kind] ?? .labelColor }

    private static let syntaxColors: [Syntax.Kind: NSColor] = [
        .comment: adaptive(light: 0x59636e, dark: 0x8b949e),
        .keyword: adaptive(light: 0xcf222e, dark: 0xff7b72),
        .string: adaptive(light: 0x0a3069, dark: 0xa5d6ff),
        .constant: adaptive(light: 0x0550ae, dark: 0x79c0ff),
        .function: adaptive(light: 0x6639ba, dark: 0xd2a8ff),
        .key: adaptive(light: 0x0550ae, dark: 0x79c0ff),
        .type: adaptive(light: 0x953800, dark: 0xffa657),
    ]

    private static func adaptive(light: Int, dark: Int) -> NSColor {
        func color(_ hex: Int) -> NSColor {
            NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 0xff) / 255, blue: CGFloat(hex & 0xff) / 255, alpha: 1)
        }
        return NSColor(name: nil) { color($0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light) }
    }
}
