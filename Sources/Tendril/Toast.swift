import SwiftUI

/// 操作の結果を伝える、短いお知らせ
struct Toast: Equatable {
    enum Kind {
        case done
        /// 直すことや、確かめることが残っている
        case warning
        /// 何も変わらなかった
        case note
        case progress
    }
    let text: String
    var kind = Kind.done

    /// 長い文と注意は、読み終わるまで待つ。日本語の 1 文字は、英語の 2 文字分と数える
    var duration: Duration {
        let length = text.unicodeScalars.reduce(0) { $0 + ($1.isASCII ? 1 : 2) }
        return .seconds(kind == .warning || length > 50 ? 4 : 2.5)
    }
}

/// ツールバーのすぐ下の中央に出す。クリックは後ろの画面に通す
struct ToastView: View {
    let toast: Toast

    private var icon: (name: String, color: Color) {
        switch toast.kind {
        case .done: ("checkmark.circle", Color(nsColor: .systemGreen))
        case .warning: ("exclamationmark.triangle", Color(nsColor: .systemOrange))
        case .note: ("info.circle", .secondary)
        case .progress: ("ellipsis.circle", .secondary)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon.name).font(.title3.weight(.medium)).foregroundStyle(icon.color).accessibilityHidden(true)
            Text(verbatim: toast.text).lineLimit(2).truncationMode(.middle)
        }
        .padding(.leading, 14).padding(.trailing, 18).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.separator) }
        .frame(maxWidth: 520)
        .allowsHitTesting(false)
        .transition(.opacity)
    }
}
