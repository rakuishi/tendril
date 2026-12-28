import SwiftUI

@MainActor
extension Text {
    /// 1 行で出し、入りきらずに「…」で省かれているかを知らせる
    func reportsCut(_ isCut: Binding<Bool>) -> some View { modifier(CutReporter(text: self, isCut: isCut)) }

    /// 「…」で省かれているときだけ、マウスを重ねると全体を出す
    func helpWhenCut(_ full: String) -> some View { CutText(text: self, full: full) }
}

/// 省かないときの幅を、見えない同じ文字で測って比べる
private struct CutReporter: ViewModifier {
    let text: Text
    @Binding var isCut: Bool
    @State private var width: CGFloat = 0
    @State private var fullWidth: CGFloat = 0

    func body(content: Content) -> some View {
        content.lineLimit(1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .background {
                text.lineLimit(1).fixedSize().hidden().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { fullWidth = $0 }
            }
            .onChange(of: fullWidth > width + 0.5) { isCut = $1 }
    }
}

private struct CutText: View {
    let text: Text
    let full: String
    @State private var isCut = false
    var body: some View { text.reportsCut($isCut).help(isCut ? full : "") }
}
