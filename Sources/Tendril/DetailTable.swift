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
    /// アバターを読み込むたびに変わる。見出しを描き直すために使う
    var avatarVersion = 0
    /// 行・ハンク単位の操作。nil なら見るだけ（コミットの内容）
    var perform: ((LineAction) -> Void)?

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
        table.menuForRow = { [weak coordinator] in coordinator?.menu(for: $0, in: $1) }
        table.pressSpace = { [weak coordinator] in coordinator?.performOnSelection(in: $0) ?? false }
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
        c.perform = perform
        let isNew = c.contentID != contentID
        let isAvatarNew = c.avatarVersion != avatarVersion
        c.avatarVersion = avatarVersion
        guard isNew || c.rows != rows else {
            if isAvatarNew, case .message? = rows.first { table.reloadData(forRowIndexes: [0], columnIndexes: [0]) }
            return
        }
        c.rows = rows
        c.contentID = contentID
        table.reloadData()
        if isNew, !rows.isEmpty { table.scrollRowToVisible(0) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var rows: [DetailRow] = []
        var contentID = ""
        var avatarVersion = 0
        var perform: ((LineAction) -> Void)?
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

        // MARK: 行・ハンク単位の操作

        /// その行が属するファイル
        private func file(at row: Int) -> FileChange? {
            for i in stride(from: row, through: 0, by: -1) {
                if case .file(let file, _, _, _) = rows[i] { return file }
            }
            return nil
        }

        /// 見出しを含む、ハンクの行の範囲
        private func hunk(at row: Int) -> Range<Int>? {
            func isHeader(_ i: Int) -> Bool { if case .line(let line) = rows[i] { line.kind == .hunk } else { false } }
            func isLine(_ i: Int) -> Bool { if case .line = rows[i] { true } else { false } }
            guard rows.indices.contains(row), isLine(row),
                  let start = stride(from: row, through: 0, by: -1).first(where: { isHeader($0) || !isLine($0) }), isHeader(start)
            else { return nil }
            return start..<(rows.indices[(start + 1)...].first { isHeader($0) || !isLine($0) } ?? rows.count)
        }

        private func changedLines(_ indexes: some Sequence<Int>) -> [DiffLine] {
            indexes.compactMap { i in
                if rows.indices.contains(i), case .line(let line) = rows[i], line.kind == .added || line.kind == .removed { line } else { nil }
            }
        }

        private func actions(_ lines: [DiffLine], of file: FileChange, isPartial: Bool, isMenu: Bool = false) -> [LineAction] {
            guard perform != nil, !lines.isEmpty, GitClient.supportsLines(file) else { return [] }
                        func title(_ operation: LineOperation) -> String {
                switch operation {
                case .stage: isPartial ? String(localized: "Stage \(lines.count) Lines")
                    : isMenu ? String(localized: "Stage Hunk") : String(localized: "Stage")
                case .unstage: isPartial ? String(localized: "Unstage \(lines.count) Lines")
                    : isMenu ? String(localized: "Unstage Hunk") : String(localized: "Unstage")
                case .discard: isPartial ? String(localized: "Discard \(lines.count) Lines")
                    : isMenu ? String(localized: "Discard Hunk") : String(localized: "Discard")
                }
            }
            func action(_ operation: LineOperation) -> LineAction {
                LineAction(title: title(operation), operation: operation, lines: lines, file: file)
            }
            return file.source == .staged ? [action(.unstage)]
                : [action(.discard), action(.stage)]
        }

        /// 見出しのボタン。ハンクの中の行を選んでいれば、その行だけを対象にする
        private func headerActions(_ row: Int, in table: NSTableView) -> [LineAction] {
            guard perform != nil, let range = hunk(at: row), let file = file(at: row) else { return [] }
            let selected = changedLines(table.selectedRowIndexes.filter(range.contains))
            return actions(selected.isEmpty ? changedLines(range) : selected, of: file, isPartial: !selected.isEmpty)
        }

        /// 選んでいる行のうち、row と同じファイル（ステージ済みと未ステージは別）のもの
        private func selectionActions(_ row: Int, in table: NSTableView) -> [LineAction] {
            guard let target = file(at: row) else { return [] }
            return actions(changedLines(table.selectedRowIndexes.filter { file(at: $0) == target }), of: target, isPartial: true)
        }

        func menu(for row: Int, in table: NSTableView) -> NSMenu? {
            guard perform != nil, rows.indices.contains(row) else { return nil }
            let actions = if table.selectedRowIndexes.contains(row) { selectionActions(row, in: table) }
                else if let range = hunk(at: row), let file = file(at: row) {
                    self.actions(changedLines(range), of: file, isPartial: false, isMenu: true)
                } else { [LineAction]() }
            guard !actions.isEmpty else { return nil }
            let menu = NSMenu()
            for action in actions.reversed() {
                if action.operation == .discard, menu.numberOfItems > 0 { menu.addItem(.separator()) }
                menu.addItem(ActionMenuItem(action.title, isDestructive: action.operation == .discard) { [perform] in perform?(action) })
            }
            return menu
        }

        /// Space：選んでいる行をステージする、または解除する
        func performOnSelection(in table: NSTableView) -> Bool {
            guard let row = table.selectedRowIndexes.first(where: { !changedLines([$0]).isEmpty }),
                  let action = selectionActions(row, in: table).last else { return false }
            perform?(action)
            return true
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard perform != nil, let table = notification.object as? NSTableView else { return }
            table.enumerateAvailableRowViews { view, row in
                if let cell = view.view(atColumn: 0) as? HunkCell { self.configure(cell, row, in: table) }
            }
        }

        private func configure(_ cell: HunkCell, _ row: Int, in table: NSTableView) {
            guard rows.indices.contains(row), case .line(let line) = rows[row] else { return }
            cell.configure(line.text, actions: headerActions(row, in: table)) { [weak self] in self?.perform?($0) }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
            if case .file = rows[row] { true } else { false }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            guard case .file = rows[row] else { return nil }
            let view = FileHeaderRowView()
            view.isFirst = row == 0
            return view
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
            if case .line(let line) = rows[row] { perform == nil || line.kind != .hunk } else { false }
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            switch rows[row] {
            case .message(let commit): MessageCell.height(of: commit, width: tableView.bounds.width)
            case .summary: 32
            case .file: 32
            case .line(let line) where line.kind == .hunk && perform != nil: HunkCell.height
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
            case .line(let line) where line.kind == .hunk && perform != nil:
                let cell = reuse(tableView, "hunk") { HunkCell() }
                configure(cell, row, in: tableView)
                return cell
            case .line(let line):
                let cell = reuse(tableView, "line") { DiffCell() }
                cell.configure(line, changed: InlineChange.range(at: row) { self.line(at: $0) },
                               syntax: file(at: row).flatMap { Syntax.of(path: $0.path) })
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

        private func line(at row: Int) -> DiffLine? {
            if rows.indices.contains(row), case .line(let line) = rows[row] { line } else { nil }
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

private final class CopyableTableView: PaneTableView {
    var menuForRow: ((Int, NSTableView) -> NSMenu?)?
    var pressSpace: ((NSTableView) -> Bool)?

    override func menu(for event: NSEvent) -> NSMenu? {
        menuForRow?(row(at: convert(event.locationInWindow, from: nil)), self) ?? super.menu(for: event)
    }

    // コミットメッセージの文字を、マウスで選べるようにする
    override func validateProposedFirstResponder(_ responder: NSResponder, for event: NSEvent?) -> Bool {
        responder is NSTextField ? true : super.validateProposedFirstResponder(responder, for: event)
    }
    /// ↑↓ は読むためのスクロールに使う（⇧ と一緒なら行の選択）
    override func keyDown(with event: NSEvent) {
        if event.charactersIgnoringModifiers == " ", pressSpace?(self) == true { return }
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

    private static func avatar(of commit: Commit, _ attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: NSSize(width: 17, height: 17), flipped: true) { rect in
            MainActor.assumeIsolated { AvatarStore.shared.draw(commit, in: rect) }
            return true
        }
        attachment.bounds = NSRect(x: 0, y: -4, width: 17, height: 17)  // 文字の高さの真ん中にそろえる
        let result = NSMutableAttributedString(attachment: attachment)
        result.addAttributes(attributes, range: NSRange(location: 0, length: result.length))
        return result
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
        add(commit.shortSHA, .code(.callout), .secondaryLabelColor, spacing: 4)
        add("", .style(.callout), .secondaryLabelColor, spacing: 4)
        let details = result.attributes(at: result.length - 1, effectiveRange: nil)
        result.append(avatar(of: commit, details))
        // アバターと名前の間を、空白 1 つより少し広げる
        result.append(NSAttributedString(string: " ", attributes: details.merging([.kern: 3]) { $1 }))
        result.append(NSAttributedString(string: commit.author + "　" + date, attributes: details))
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
            Text("\(files) files changed").font(.body)
            LineCounts(added: added, removed: removed)
            Spacer()
        }
        .padding(.horizontal, 14).frame(maxHeight: .infinity)
    }
}

/// ファイル見出しの行。上下の線を持つ。ペインの一番上に貼り付いている間は出さない。
/// 上はウインドウのバーの線と、下は macOS が引く線と重なり、そこだけ太く見えてしまうため
private final class FileHeaderRowView: NSTableRowView {
    var isFirst = false { didSet { needsLayout = true } }
    override var isFloating: Bool { didSet { needsLayout = true } }
    private final class Line: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.separatorColor.setFill()
            bounds.fill()
        }
    }
    private let top = Line(), bottom = Line()

    override init(frame: NSRect) {
        super.init(frame: frame)
        for line in [top, bottom] { addSubview(line) }
    }
    required init?(coder: NSCoder) { fatalError() }

    /// セルはあとから足されるので、線を一番手前に置き直す
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        guard subview !== top, subview !== bottom else { return }
        for line in [top, bottom] { addSubview(line, positioned: .above, relativeTo: nil) }
    }
    override func layout() {
        super.layout()
        top.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
        bottom.frame = NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1)
        top.isHidden = isFirst || isFloating
        bottom.isHidden = isFloating
    }
    // 背景は FileHeaderRow が描く
    override func drawBackground(in dirtyRect: NSRect) {}
    override func drawSeparator(in dirtyRect: NSRect) {}
}

private struct FileHeaderRow: View {
    let file: FileChange
    let added: Int?, removed: Int?
    let label: String?
    var body: some View {
        HStack(spacing: 8) {
            FileRow(file: file).font(.body)
            if let label { Text(label).font(.callout).foregroundStyle(.secondary).fixedSize() }
            Spacer(minLength: 8)
            LineCounts(added: added, removed: removed)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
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
    /// 行の中で変わった部分
    private var changed: NSRange?
    private var tokens: [(range: NSRange, kind: Syntax.Kind)] = []

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    func configure(_ line: DiffLine, changed: NSRange?, syntax: Syntax?) {
        self.line = line
        self.changed = changed
        tokens = line.kind == .hunk || line.kind == .note ? [] : syntax?.tokens(in: line.text) ?? []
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
        let numberColor: NSColor = selected ? color : .secondaryLabelColor
        for (i, number) in [line.oldNumber, line.newNumber].enumerated() {
            guard let number else { continue }
            let text = "\(number)" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: Self.numberFont, .foregroundColor: numberColor]
            text.draw(at: NSPoint(x: Self.numberWidth * CGFloat(i + 1) - 6 - text.size(withAttributes: attributes).width, y: 2),
                      withAttributes: attributes)
        }
        let x = Self.numberWidth * 2
        (mark as NSString).draw(at: NSPoint(x: x + 2, y: 1), withAttributes: [.font: Self.font, .foregroundColor: color])
        let text = NSMutableAttributedString(string: line.text, attributes: [.font: Self.font, .foregroundColor: color, .paragraphStyle: Self.wrapping])
        if !selected {
            for token in tokens { text.addAttribute(.foregroundColor, value: Palette.syntax(token.kind), range: token.range) }
        }
        if !selected, let changed, NSMaxRange(changed) <= text.length {
            text.addAttribute(.backgroundColor, value: line.kind == .added ? Palette.addedText : Palette.removedText, range: changed)
        }
        text.draw(
            with: NSRect(x: x + Self.markWidth, y: 1, width: bounds.width - Self.gutter, height: bounds.height),
            options: Self.options, context: nil)
    }
}
