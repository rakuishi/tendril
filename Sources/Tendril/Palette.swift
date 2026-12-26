import SwiftUI

/// 変更の種類を表す色。
enum Palette {
    /// 追加・削除は、Claude Code の変更行数と同じ緑と赤。ライトでは、白地で読めるよう同じ色合いで濃くする
    static let added = dynamic(light: 0x1A7F37, dark: 0x34D45D)
    static let removed = dynamic(light: 0xC2413B, dark: 0xF49D99)
    /// それ以外は、システムの色に灰色を混ぜて彩度を落とす
    static let modified = muted(.systemOrange)
    static let renamed = muted(.systemBlue)

    /// 差分の行の背景
    static let addedBackground = dynamic(light: 0x1A7F37, dark: 0x34D45D, alpha: 0.12)
    static let removedBackground = dynamic(light: 0xC2413B, dark: 0xF49D99, alpha: 0.12)

    private static func dynamic(light: Int, dark: Int, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
        }
    }

    private static func muted(_ color: NSColor) -> NSColor {
        color.blended(withFraction: 0.35, of: .systemGray) ?? color
    }
}
