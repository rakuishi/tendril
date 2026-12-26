import AppKit

/// 文字の大きさは、すべて HIG（Apple のデザイン指針）の macOS 用テキストスタイルから選ぶ。
/// title2 = 17 / title3 = 15 / body = 13 / callout = 12 / subheadline = 11
extension NSFont {
    static func style(_ style: TextStyle, weight: Weight = .regular) -> NSFont {
        .systemFont(ofSize: preferredFont(forTextStyle: style).pointSize, weight: weight)
    }
    /// 等幅（コード・SHA）
    static func code(_ style: TextStyle) -> NSFont {
        .monospacedSystemFont(ofSize: preferredFont(forTextStyle: style).pointSize, weight: .regular)
    }
    /// 数字だけ等幅（日時・行番号）
    static func digits(_ style: TextStyle) -> NSFont {
        .monospacedDigitSystemFont(ofSize: preferredFont(forTextStyle: style).pointSize, weight: .regular)
    }
}
