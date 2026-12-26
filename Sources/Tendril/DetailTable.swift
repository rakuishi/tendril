import SwiftUI
import TendrilCore

enum DetailRow: Equatable {
    case message(Commit)
    case summary(files: Int, added: Int, removed: Int)
    case file(FileChange, added: Int?, removed: Int?, label: String? = nil)
    case line(DiffLine)
    case image(old: Data?, new: Data?)
    case note(String)
}

/// ④の中身を 1 本のスクロールで見せる表。ファイル名の行は、スクロール中も上に残る。
/// 差分の行を選んで ⌘C でコピーできる。
struct DetailTable: NSViewRepresentable {
    let rows: [DetailRow]
    /// これが変わったら先頭まで戻す
    let contentID: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let coordinator = context.coordinator
        let table = CopyableTableView()
        table.pane = 3
        table.addTableColumn(NSTableColumn(identifier: .init("detail")))
        table.headerView = nil
        table.style = .plain
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.floatsGroupRows = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = coordinator
        table.delegate = coordinator
        table.setAccessibilityLabel(String(localized: "Diff"))
        table.copyText = { [weak coordinator] in coordinator?.text(at: $0) ?? "" }
        table.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(coordinator, selector: #selector(Coordinator.frameChanged(_:)),
                                               name: NSView.frameDidChangeNotification, object: table)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let c = context.coordinator
        let isNew = c.contentID != contentID
        guard isNew || c.rows != rows else { return }
        c.rows = rows
        c.contentID = contentID
        table.reloadData()
        if isNew, !rows.isEmpty { table.scrollRowToVisible(0) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var rows: [DetailRow] = []
        var contentID = ""
        private var width: CGFloat = 0

        @objc func frameChanged(_ notification: Notification) {
            guard let table = notification.object as? NSTableView, table.bounds.width != width else { return }
            width = table.bounds.width
            // 表のレイアウト中に呼ばれるので、終わってから高さを計算し直す
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<table.numberOfRows))
                }
            }
        }

        func text(at indexes: IndexSet) -> String {
            indexes.compactMap { i in
                if rows.indices.contains(i), case .line(let line) = rows[i] { line.text } else { nil }
            }.joined(separator: "\n")
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .file = rows[row] { true } else { false }
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            if case .line = rows[row] { true } else { false }
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch rows[row] {
            case .message(let commit): MessageCell.height(of: commit, width: tableView.bounds.width)
            case .summary: 32
            case .file: 32
            case .line(let line): DiffCell.height(of: line, width: tableView.bounds.width)
            case .image: 260
            case .note(let text): CGFloat(text.split(separator: "\n").count) * 18 + 20
            }
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            switch rows[row] {
            case .message(let commit):
                let cell = reuse(tableView, "message") { MessageCell() }
                cell.configure(commit)
                return cell
            case .line(let line):
                let cell = reuse(tableView, "line") { DiffCell() }
                cell.configure(line)
                return cell
            case .summary(let files, let added, let removed):
                return host(tableView, "summary", SummaryRow(files: files, added: added, removed: removed))
            case .file(let file, let added, let removed, let label):
                return host(tableView, "file", FileHeaderRow(file: file, added: added, removed: removed, label: label))
            case .image(let old, let new):
                return host(tableView, "image", ImageRow(old: old, new: new))
            case .note(let text):
                return host(tableView, "note", Text(text).font(.body).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading).padding(.horizontal, 14))
            }
        }

        private func reuse<T: NSView>(_ table: NSTableView, _ name: String, make: () -> T) -> T {
            let id = NSUserInterfaceItemIdentifier(name)
            let view = table.makeView(withIdentifier: id, owner: nil) as? T ?? make()
            view.identifier = id
            return view
        }

        private func host<V: View>(_ table: NSTableView, _ name: String, _ content: V) -> NSView {
            let view: NSHostingView<V> = reuse(table, name) {
                let view = NSHostingView(rootView: content)
                view.sizingOptions = []
                return view
            }
            view.rootView = content
            return view
        }
    }
}

private final class CopyableTableView: PaneTableView, NSMenuItemValidation {
    var copyText: ((IndexSet) -> String)?

    // コミットメッセージの文字を、マウスで選べるようにする
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        responder is NSTextField ? true : super.validateProposedFirstResponder(responder, for: event)
    }
    /// ↑↓ は読むためのスクロールに使う（⇧ と一緒なら行の選択）
    override func keyDown(with event: NSEvent) {
        let step: CGFloat? = switch event.specialKey {
        case .upArrow: -54
        case .downArrow: 54
        default: nil
        }
        guard let step, event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]),
              let scroll = enclosingScrollView else { return super.keyDown(with: event) }
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y += step
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
    }
    @objc func copy(_ sender: Any?) {
        guard let text = copyText?(selectedRowIndexes) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : true
    }
}

// MARK: メッセージ

/// 件名・本文・作者。本文は省略せず、すべて表示する。
private final class MessageCell: NSTableCellView {
    private static let inset = NSSize(width: 14, height: 12)
    private let label = NSTextField(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.isSelectable = true
        label.allowsEditingTextAttributes = true  // 選択しても書式を保つ
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    func configure(_ commit: Commit) { label.attributedStringValue = Self.text(of: commit) }

    override func layout() {
        super.layout()
        label.frame = bounds.insetBy(dx: Self.inset.width, dy: Self.inset.height)
    }

    static func height(of commit: Commit, width: CGFloat) -> CGFloat {
        let label = NSTextField(wrappingLabelWithString: "")
        label.attributedStringValue = text(of: commit)
        let size = NSSize(width: max(width - inset.width * 2, 50), height: .greatestFiniteMagnitude)
        return ceil(label.sizeThatFits(size).height) + inset.height * 2
    }

    private static func text(of commit: Commit) -> NSAttributedString {
        let result = NSMutableAttributedString()
        func add(_ text: String, _ font: NSFont, _ color: NSColor, spacing: CGFloat) {
            let style = NSMutableParagraphStyle()
            style.paragraphSpacingBefore = spacing
            style.lineSpacing = 2
            result.append(NSAttributedString(string: (result.length > 0 ? "\n" : "") + text,
                                             attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style]))
        }
        add(commit.subject, .style(.title2, weight: .semibold), .labelColor, spacing: 0)
        let date = commit.date.formatted(date: .numeric, time: .shortened)
        add("\(commit.author)　\(date)　\(commit.shortSHA)", .style(.callout), .secondaryLabelColor, spacing: 4)
        for (i, line) in commit.body.components(separatedBy: "\n").enumerated() where !commit.body.isEmpty {
            add(line, .style(.body), .labelColor, spacing: i == 0 ? 10 : 0)
        }
        return result
    }
}

// MARK: まとめ・ファイル名・画像

private struct LineCounts: View {
    let added: Int?, removed: Int?
    var body: some View {
        HStack(spacing: 6) {
            if let added { Text(verbatim: "+\(added)").foregroundStyle(Color(nsColor: Palette.added)) }
            if let removed { Text(verbatim: "−\(removed)").foregroundStyle(Color(nsColor: Palette.removed)) }
        }
        .font(.callout.weight(.medium).monospacedDigit()).fixedSize()
    }
}

private struct SummaryRow: View {
    let files: Int, added: Int, removed: Int
    var body: some View {
        HStack(spacing: 10) {
            Text("\(files) files changed").font(.headline)
            LineCounts(added: added, removed: removed)
            Spacer()
        }
        .padding(.horizontal, 14).frame(maxHeight: .infinity)
    }
}

private struct FileHeaderRow: View {
    let file: FileChange
    let added: Int?, removed: Int?
    let label: String?
    var body: some View {
        HStack(spacing: 8) {
            FileRow(file: file).font(.headline)
            if let label { Text(label).font(.callout).foregroundStyle(.secondary).fixedSize() }
            Spacer(minLength: 8)
            LineCounts(added: added, removed: removed)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) { Divider() }
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct ImageRow: View {
    let old: Data?, new: Data?
    var body: some View {
        HStack(spacing: 24) {
            if let old { preview(String(localized: "Before"), old) }
            if let new { preview(String(localized: "After"), new) }
        }
        .padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func preview(_ title: String, _ data: Data) -> some View {
        VStack(spacing: 6) {
            if let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit()
                    .frame(maxWidth: image.size.width, maxHeight: image.size.height)
            } else {
                Text("Can’t display this image")
            }
            Text(verbatim: "\(title)　\(ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file))")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

// MARK: 差分の行

/// 差分の 1 行。長い行は折り返す。
private final class DiffCell: NSTableCellView {
    private static let font = NSFont.code(.body)
    private static let numberFont = NSFont.digits(.subheadline)
    private static let charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
    private static let lineHeight: CGFloat = 18
    private static let numberWidth: CGFloat = 44
    private static let markWidth: CGFloat = 14
    private static let gutter = numberWidth * 2 + markWidth + 6
    private static let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
    private static let wrapping: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byCharWrapping
        return style
    }()

    private var line: DiffLine?

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    func configure(_ line: DiffLine) {
        self.line = line
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue(line.kind == .added ? String(localized: "Added:") + " " + line.text : line.kind == .removed ? String(localized: "Deleted:") + " " + line.text : line.text)
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    static func height(of line: DiffLine, width: CGFloat) -> CGFloat {
        let width = width - gutter
        guard width > 20 else { return lineHeight }
        // 半角だけで収まる行がほとんどなので、文字数だけで判断して速くする
        if CGFloat(line.text.utf8.count) * charWidth <= width { return lineHeight }
        let rect = (line.text as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude), options: options,
            attributes: [.font: font, .paragraphStyle: wrapping])
        return max(lineHeight, ceil(rect.height) + 2)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let line else { return }
        let selected = backgroundStyle == .emphasized
        let (background, mark): (NSColor?, String) = switch line.kind {
        case .added: (Palette.addedBackground, "+")
        case .removed: (Palette.removedBackground, "-")
        case .hunk: (.systemGray.withAlphaComponent(0.1), "")
        case .context, .note: (nil, "")
        }
        if !selected, let background {
            background.setFill()
            bounds.fill()
        }
        let isInfo = line.kind == .hunk || line.kind == .note
        let color: NSColor = selected ? .alternateSelectedControlTextColor : (isInfo ? .secondaryLabelColor : .labelColor)
        let numberColor: NSColor = selected ? color : .tertiaryLabelColor
        for (i, number) in [line.oldNumber, line.newNumber].enumerated() {
            guard let number else { continue }
            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.numberFont, .foregroundColor: numberColor]
            text.draw(at: NSPoint(x: Self.numberWidth * CGFloat(i + 1) - 6 - text.size(withAttributes: attributes).width, y: 2),
                      withAttributes: attributes)
        }
        let x = Self.numberWidth * 2
        (mark as NSString).draw(at: NSPoint(x: x + 2, y: 1), withAttributes: [.font: Self.font, .foregroundColor: color])
        (line.text as NSString).draw(
            with: NSRect(x: x + Self.markWidth, y: 1, width: bounds.width - Self.gutter, height: bounds.height),
            options: Self.options, attributes: [.font: Self.font, .foregroundColor: color, .paragraphStyle: Self.wrapping])
    }
}
