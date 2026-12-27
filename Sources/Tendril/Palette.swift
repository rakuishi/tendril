import SwiftUI

/// 変更の種類を表す色。
enum Palette {
    /// 追加・削除は、Claude Code の変更行数と同じ緑と赤。ライトでは、白地で読めるよう同じ色合いで濃くする
    static let added = dynamic(light: 0x1A7F37, dark: 0x34D45D)
    static let removed = dynamic(light: 0xC2413B, dark: 0xF49D99)
    /// それ以外も、追加・削除と同じ明るさと鮮やかさにそろえる
    static let modified = dynamic(light: 0x2F6DC2, dark: 0x82B4F7)
    static let renamed = dynamic(light: 0x7A4FBF, dark: 0xC4A5F3)
    static let untracked = dynamic(light: 0x6E7781, dark: 0x9BA1A8)

    /// 履歴の線と、ブランチのラベル。アプリのアイコンのつるから取る。
    /// 先頭の緑が手元のブランチで、続きは枝が増えたときに使う
    static let branches = [
        dynamic(light: 0x2E9A5C, dark: 0x4DB87A), dynamic(light: 0x1669BA, dark: 0x4C86D9),
        dynamic(light: 0x128F88, dark: 0x2FB5B0), dynamic(light: 0x187EB2, dark: 0x2F9CCB),
    ]
    /// リモートのブランチと、上流にだけあるコミットの線。つるの先端の黄緑
    static let remoteBranch = dynamic(light: 0xAEB520, dark: 0xD3D94A)
    /// HEAD のラベルの背景。同じ緑のほかのブランチより濃くする
    static let headOpacity = 0.38

    /// 差分の行の背景
    static let addedBackground = dynamic(light: 0x2DA44E, dark: 0x569C51, lightAlpha: 0.13, darkAlpha: 0.2)
    static let removedBackground = dynamic(light: 0xE5534B, dark: 0xE25B56, lightAlpha: 0.12, darkAlpha: 0.2)
    /// 行の中で変わった部分。行の背景に重ねる
    static let addedText = dynamic(light: 0x2DA44E, dark: 0x2FBA51, lightAlpha: 0.25, darkAlpha: 0.22)
    static let removedText = dynamic(light: 0xE5534B, dark: 0xFE8284, lightAlpha: 0.22, darkAlpha: 0.22)

    private static func dynamic(light: Int, dark: Int, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let hex = isDark ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: isDark ? darkAlpha : lightAlpha)
        }
    }
}
