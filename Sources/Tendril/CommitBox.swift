import SwiftUI
import TendrilCore

/// コミットメッセージの入力欄と、どこに入れるかのプルダウン、Commit ボタン
struct CommitBox: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sidebarRowSize) private var rowSize

    var body: some View {
        @Bindable var model = model
        let metrics = SidebarMetrics(rowSize), target = model.fixupTarget
        VStack(spacing: 8) {
            VStack(spacing: 0) {
                MessageEditor(field: .subject, text: target.map { .constant($0.subject) } ?? $model.commitSubject, isEditable: target == nil, placeholder: String(localized: "Subject"), textStyle: metrics.textStyle)
                    .frame(height: metrics.rowHeight + 2)
                Divider().padding(.horizontal, 8)
                MessageEditor(field: .body, text: target.map { .constant($0.body) } ?? $model.commitBody, isEditable: target == nil, placeholder: String(localized: "Body"), textStyle: metrics.textStyle)
                    .frame(height: 80)
            }
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            HStack(spacing: 8) {
                CommitDestinationPicker(targets: model.commitTargets, unpushed: model.unpushedTargets, selection: model.commitDestination,
                                        font: .style(metrics.textStyle), isEnabled: !model.isCommitting && model.status.operation == nil) { model.setDestination($0) }
                Spacer()
                Button {
                    // 日本語の変換中なら、今の文字で確定してからコミットする
                    (NSApp.keyWindow?.firstResponder as? NSTextView)?.unmarkText()
                    model.commitStaged()
                } label: {
                    // 文字は見えなくするだけにして、ボタンの幅を変えない
                    Text(verbatim: target != nil ? "Fixup" : model.isAmending ? "Amend" : "Commit")
                        .opacity(model.isCommitting ? 0 : 1)
                        .overlay { if model.isCommitting { ProgressView().controlSize(.small) } }
                }
                    .keyboardShortcut(.return)
                    .help("⌘Return")
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canCommit)
            }
        }
        .padding(12)
    }
}

/// 文字の取り消し（⌘Z）を、アプリの操作の取り消しと分けて扱えるようにした入力欄
struct MessageEditor: NSViewRepresentable {
    enum Field { case subject, body }
    let field: Field
    @Binding var text: String
    /// Fixup では、混ぜる先のメッセージを見せるだけにする
    var isEditable = true
    let placeholder: String
    let textStyle: NSFont.TextStyle

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let view = MessageTextView()
        view.field = field
        view.delegate = context.coordinator
        view.placeholder = placeholder
        view.font = .style(textStyle)
        view.textColor = .labelColor
        view.drawsBackground = false
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.textContainerInset = NSSize(width: 4, height: 7)
        view.isVerticallyResizable = true
        if field == .subject {
            // 1 行だけの欄。長い件名は折り返さず、横に送る
            view.isHorizontallyResizable = true
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = false
            view.textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        view.autoresizingMask = [.width]
        view.setAccessibilityLabel(placeholder)
        let scroll = NSScrollView()
        scroll.documentView = view
        scroll.hasVerticalScroller = field == .body
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? NSTextView else { return }
        if view.isEditable != isEditable {
            view.isEditable = isEditable
            view.textColor = isEditable ? .labelColor : .tertiaryLabelColor
        }
        // システム設定で大きさを変えたら、すぐに合わせる
        let font = NSFont.style(textStyle)
        if view.font != font { view.font = font; view.needsDisplay = true }
        guard view.string != text, !view.hasMarkedText() else { return }
        view.string = text
        // コミットなどで中身を入れ替えたあとは、前の文章の取り消しを残さない
        context.coordinator.undo.removeAllActions()
        view.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MessageEditor
        let undo = UndoManager()
        init(_ parent: MessageEditor) { self.parent = parent }

        func undoManager(for view: NSTextView) -> UndoManager? { undo }
        func textDidChange(_ notification: Notification) {
            if let view = notification.object as? NSTextView { parent.text = view.string }
        }
        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            let panes = PaneController.current
            switch (parent.field, selector) {
            case (.subject, #selector(NSResponder.insertNewline(_:))), (.subject, #selector(NSResponder.moveDown(_:))),
                 (.subject, #selector(NSResponder.insertTab(_:))): panes?.focusMessage(.body)
            case (.body, #selector(NSResponder.insertBacktab(_:))): panes?.focusMessage(.subject)
            case (.body, #selector(NSResponder.moveUp(_:))) where Self.isCaret(in: view, atEdge: .minY): panes?.focusMessage(.subject)
            case (.body, #selector(NSResponder.moveDown(_:))) where Self.isCaret(in: view, atEdge: .maxY): panes?.focusPane(2)
            case (_, #selector(NSResponder.insertTab(_:))): view.window?.selectNextKeyView(nil)
            case (_, #selector(NSResponder.insertBacktab(_:))): view.window?.selectPreviousKeyView(nil)
            case (_, #selector(NSResponder.cancelOperation(_:))): panes?.focusPane(2)
            default: return false
            }
            return true
        }

        /// カーソルが、見た目の最初の行（minY）か最後の行（maxY）にあるか。折り返しも 1 行と数える
        private static func isCaret(in view: NSTextView, atEdge edge: NSRectEdge) -> Bool {
            let range = view.selectedRange()
            guard range.length == 0, let window = view.window else { return false }
            func y(_ location: Int) -> CGFloat {
                window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(location: location, length: 0), actualRange: nil)).midY
            }
            return abs(y(range.location) - y(edge == .minY ? 0 : (view.string as NSString).length)) < 2
        }
    }
}

final class MessageTextView: NSTextView {
    var field = MessageEditor.Field.body
    var placeholder = ""

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, isEditable, !hasMarkedText() else { return }
        let origin = NSPoint(x: textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0), y: textContainerInset.height)
        (placeholder as NSString).draw(at: origin, withAttributes: [.font: font ?? .style(.body), .foregroundColor: NSColor.placeholderTextColor])
    }
    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}
