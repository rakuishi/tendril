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

    private var symbol: (icon: Icon, color: Color) {
        switch toast.kind {
        case .done: (.done, Color(nsColor: .systemGreen))
        case .warning: (.warning, Color(nsColor: .systemOrange))
        case .note: (.info, .secondary)
        case .progress: (.progress, .secondary)
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(icon: symbol.icon).font(.title3.weight(.medium)).foregroundStyle(symbol.color).accessibilityHidden(true)
            Text(verbatim: toast.text).lineLimit(2).truncationMode(.middle)
        }
        .padding(.leading, 14).padding(.trailing, 18).padding(.vertical, 10)
        // 影は帯だけに付ける。全体に付けると、文字にも影が出る
        .background { Capsule().fill(Color(nsColor: Palette.toast)).shadow(color: .black.opacity(0.25), radius: 10, y: 4) }
        .overlay { Capsule().strokeBorder(.separator) }
        .frame(maxWidth: 520)
        .allowsHitTesting(false)
    }
}

/// お知らせの出し入れ。iOS の通知バナーに似せて、上端の外から降りてきて、上へ戻って消える
struct ToastLayer: View {
    let toast: Toast?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion
    /// ツールバーと 2 行の帯の高さを足しても、ウインドウの外に隠れる距離
    private static let hiddenOffset: CGFloat = -130

    private var animation: Animation {
        if reducesMotion { return .easeOut(duration: 0.2) }
        // 消えるときは、目を引かないように弾ませない
        return toast == nil ? .smooth(duration: 0.35) : .spring(duration: 0.5, bounce: 0.15)
    }

    var body: some View {
        ZStack(alignment: .top) {
            if let toast {
                ToastView(toast: toast)
                    .padding(.top, 10)
                    .transition(reducesMotion ? .opacity : .offset(y: Self.hiddenOffset))
            }
        }
        // 後ろの画面の変化まで弾まないように、ここだけに付ける
        .animation(animation, value: toast)
    }
}
