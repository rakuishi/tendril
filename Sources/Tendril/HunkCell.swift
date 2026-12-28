import AppKit
import TendrilCore

/// ④の行・ハンク単位の操作 1 つ分
struct LineAction {
    let title: String
    let operation: LineOperation
    let lines: [DiffLine]
    let file: FileChange
}

/// ハンクの見出し。右端に、そのハンクへの操作のボタンを置く。
final class HunkCell: NSView {
    static let height: CGFloat = 28
    private let label = NSTextField(labelWithString: "")
    private let buttons = NSStackView()
    private var actions: [LineAction] = []
    private var perform: ((LineAction) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .code(.callout)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        buttons.spacing = 6
        buttons.setHuggingPriority(.required, for: .horizontal)
        for view in [label, buttons] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: label.trailingAnchor, constant: 8),
            buttons.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ text: String, actions: [LineAction], perform: @escaping (LineAction) -> Void) {
        label.stringValue = text
        self.perform = perform
        let titles = actions.map(\.title)
        // 押している途中のボタンを作り直さないよう、表示が変わるときだけ入れ替える
        if titles != self.actions.map(\.title) {
            buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for (i, title) in titles.enumerated() {
                let button = NSButton(title: title, target: self, action: #selector(press(_:)))
                button.tag = i
                button.controlSize = .small
                button.font = .style(.subheadline)
                button.bezelStyle = .push
                button.refusesFirstResponder = true
                buttons.addArrangedSubview(button)
            }
        }
        self.actions = actions
    }

    @objc private func press(_ sender: NSButton) {
        if actions.indices.contains(sender.tag) { perform?(actions[sender.tag]) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemGray.withAlphaComponent(0.1).setFill()
        bounds.fill()
    }
}

/// クロージャで動くメニュー項目
extension NSPasteboard {
    /// クリップボードの内容を、この文字に置き換える
    static func copy(_ text: String) {
        general.clearContents()
        general.setString(text, forType: .string)
    }
}

final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, isDestructive: Bool = false, isEnabled: Bool = true, _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        // 送り先が無い項目は、メニューが押せなくする
        target = isEnabled ? self : nil
        if !isEnabled { action = nil }
        if isDestructive {
            attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: Palette.removed, .font: NSFont.menuFont(ofSize: 0)])
        }
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}
