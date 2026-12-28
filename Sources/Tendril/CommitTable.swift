import SwiftUI
import TendrilCore

/// 履歴の表。行数が多いので NSTableView で描く。
struct CommitTable: NSViewRepresentable {
    let commits: [Commit]
    let graph: [GraphRow]
    let remoteOnly: Set<String>
    let unpushed: Set<String>
    let labels: [String: [RefLabel]]
    /// ④に出しているコミット。複数選んでいるときは、最後に選んだもの
    let selection: String?
    let avatarVersion: Int
    /// ドラッグできるか。メニューでブランチを作れるか
    let canBranch: Bool
    let onDrag: ([Commit]) -> Void
    let onNewBranch: (Commit) -> Void
    let canFixup: (Commit) -> Bool
    let onFixup: (Commit) -> Void
    /// 選んだコミットを打ち消すメニュー。出さないときは nil
    let revertItem: ([Commit]) -> RevertItem?
    let onSelect: (String) -> Void
    let onReachEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = PaneTableView()
        table.pane = 2
        table.addTableColumn(NSTableColumn(identifier: .init("commit")))
        table.headerView = nil
        table.style = .fullWidth
        table.rowHeight = CommitCell.height
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setAccessibilityLabel(String(localized: "Commits"))
        table.menu = NSMenu()
        table.menu?.delegate = context.coordinator
        context.coordinator.table = table
        table.copyText = { [weak coordinator = context.coordinator] in coordinator?.text(at: $0) ?? "" }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        let old = coordinator.parent
        coordinator.parent = self
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        let isReloaded = !coordinator.isLoaded || old.commits != commits || old.labels != labels || old.remoteOnly != remoteOnly || old.unpushed != unpushed
        if isReloaded {
            coordinator.isLoaded = true
            table.reloadData()
        } else if old.avatarVersion != avatarVersion {
            coordinator.redraw()
        }
        let row = commits.firstIndex { $0.sha == selection }
        var rows = row.map { IndexSet(integer: $0) } ?? []
        if let selection, coordinator.selected.contains(selection) {
            // 複数の選択を保つ。読み直しで行がずれたら、同じコミットを選び直す
            guard isReloaded else { return }
            rows.formUnion(IndexSet(commits.indices.filter { coordinator.selected.contains(commits[$0].sha) }))
        }
        coordinator.selected = Set(rows.map { commits[$0].sha })
        guard table.selectedRowIndexes != rows else { return }
        table.selectRowIndexes(rows, byExtendingSelection: false)
        if let row { table.scrollRowToVisible(row) }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var parent: CommitTable
        weak var table: NSTableView?
        var isUpdating = false
        var isLoaded = false
        /// 選んでいるコミット。行の番号は読み直すと変わるので、SHA で覚える
        var selected: Set<String> = []
        init(_ parent: CommitTable) {
            self.parent = parent
            super.init()
            // 「5 分前」などの表示を進める
            Task { [weak self] in
                while true {
                    try? await Task.sleep(for: .seconds(60))
                    guard let self else { return }
                    self.redraw()
                }
            }
        }

        func redraw() {
            table?.enumerateAvailableRowViews { row, _ in
                (row.view(atColumn: 0) as? CommitCell)?.needsDisplay = true
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.commits.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? CommitCell ?? CommitCell()
            cell.identifier = id
            let commit = parent.commits[row]
            cell.configure(commit: commit, graph: parent.graph[row], previous: row > 0 ? parent.graph[row - 1] : nil,
                           next: row + 1 < parent.graph.count ? parent.graph[row + 1] : nil, labels: parent.labels[commit.sha] ?? [],
                           isRemoteOnly: parent.remoteOnly.contains(commit.sha),
                           isUnpushed: parent.unpushed.contains(commit.sha))
            if row >= parent.commits.count - 30 {
                DispatchQueue.main.async { self.parent.onReachEnd() }
            }
            return cell
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard parent.canBranch else { return nil }
            return parent.commits[row].sha as NSString
        }
        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes rows: IndexSet) {
            parent.onDrag(rows.filter(parent.commits.indices.contains).map { parent.commits[$0] })
        }
        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
            parent.onDrag([])
            DropTip.shared.hide()
        }

        /// 行の無いところでは空のままにする。空のメニューは開かない
        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, parent.commits.indices.contains(table.clickedRow) else { return }
            let commit = parent.commits[table.clickedRow]
            // 選んでいる行の上なら、選んでいるコミット全部を対象にする
            let rows = table.selectedRowIndexes.contains(table.clickedRow) ? table.selectedRowIndexes : [table.clickedRow]
            if rows.count == 1, parent.canFixup(commit) {
                menu.addItem(ActionMenuItem(String(localized: "Fixup This Commit")) { [parent] in parent.onFixup(commit) })
            }
            let commits = rows.filter(parent.commits.indices.contains).map { parent.commits[$0] }
            if let item = parent.revertItem(commits) {
                menu.addItem(ActionMenuItem(item.title, isEnabled: item.isEnabled, item.action))
            }
            if parent.canBranch, rows.count == 1 {
                menu.addItem(ActionMenuItem(String(localized: "New Branch…")) { [parent] in parent.onNewBranch(commit) })
            }
            menu.addItem(ActionMenuItem(String(localized: "Copy SHA and Subject")) { [self] in NSPasteboard.copy(text(at: rows)) })
        }

        /// コピーする文字。git log --oneline と同じ形で、一覧の順に 1 行に 1 つずつ並べる
        func text(at rows: IndexSet) -> String {
            rows.filter(parent.commits.indices.contains).map { parent.commits[$0].shortSHA + " " + parent.commits[$0].subject }.joined(separator: "\n")
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table = notification.object as? NSTableView else { return }
            guard table.selectedRow >= 0 else {
                // ④に出しているコミットの選択は外さない
                guard let row = parent.commits.firstIndex(where: { $0.sha == parent.selection }) else { return }
                return table.selectRowIndexes([row], byExtendingSelection: false)
            }
            selected = Set(table.selectedRowIndexes.map { parent.commits[$0].sha })
            parent.onSelect(parent.commits[table.selectedRow].sha)
        }
    }
}

/// ← → で隣のペインへ移れ、選んだ行を ⌘C でコピーできる表（③④）
class PaneTableView: NSTableView, NSMenuItemValidation {
    var pane = 0
    var copyText: ((IndexSet) -> String)?

    @objc func copy(_ sender: Any?) {
        guard let text = copyText?(selectedRowIndexes) else { return }
        NSPasteboard.copy(text)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.action == #selector(copy(_:)) ? !selectedRowIndexes.isEmpty : true
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch event.specialKey {
        case .leftArrow where modifiers.isEmpty: PaneController.current?.focusPane(pane - 1)
        case .rightArrow where modifiers.isEmpty: PaneController.current?.focusPane(pane + 1)
        default: super.keyDown(with: event)
        }
    }
}

final class CommitCell: NSTableCellView {
    /// 行の内側の余白。上下左右に同じだけ足す
    private static let inset: CGFloat = 4
    static let height: CGFloat = 48 + inset * 2
    /// 枝の線の間隔。丸（直径 8）が隣の線に触れない範囲で詰める
    private static let laneWidth: CGFloat = 8
    /// レーンの線の中心
    private static func laneX(_ lane: Int) -> CGFloat { CGFloat(lane) * laneWidth + 11 + inset }
    private static let maxLanes = 10
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    private var commit: Commit?
    private var graph = GraphRow()
    // 前後の行。合流する線を、行をまたいで描くために使う
    private var previous: GraphRow?
    private var next: GraphRow?
    private var labels: [RefLabel] = []
    private var isRemoteOnly = false
    private var isUnpushed = false

    /// 「5 分前」「昨日」など。アプリの表示の言語に合わせる
    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "ja")
        f.unitsStyle = .short
        f.dateTimeStyle = .named
        return f
    }()
    private static func text(of date: ListedDate) -> String {
        switch date {
        case .absolute(let text): return text
        case .relative(let value, let unit):
            var components = DateComponents()
            components.setValue(value, for: unit)
            return relativeFormatter.localizedString(from: components)
        }
    }
    /// 一番長い日時の幅。日時と SHA を出せる広さがあるかを決めるのに使う
    private static let dateWidth = [.absolute("2000/00/00"), .relative(-54, .minute), .relative(-20, .hour), .relative(-1, .day)].map {
        ceil((text(of: $0) as NSString).size(withAttributes: [.font: NSFont.digits(.callout)]).width) + 1
    }.max()!

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    func configure(commit: Commit, graph: GraphRow, previous: GraphRow?, next: GraphRow?, labels: [RefLabel], isRemoteOnly: Bool,
                   isUnpushed: Bool) {
        self.commit = commit
        self.graph = graph
        self.previous = previous
        self.next = next
        self.labels = labels
        self.isRemoteOnly = isRemoteOnly
        self.isUnpushed = isUnpushed
        let note = isRemoteOnly ? String(localized: "Only on the remote") : isUnpushed ? String(localized: "Not pushed yet") : nil
        let date = Self.dateFormatter.string(from: commit.date)
        toolTip = [commit.subject, commit.sha, "\(commit.author)　\(date)", note].compactMap { $0 }.joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue([commit.subject, commit.author, date, note].compactMap { $0 }.joined(separator: ", "))
        needsDisplay = true
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let commit else { return }
        let selected = backgroundStyle == .emphasized
        let primary: NSColor = selected ? .alternateSelectedControlTextColor : .labelColor
        let secondary: NSColor = selected ? .alternateSelectedControlTextColor.withAlphaComponent(0.8) : .secondaryLabelColor

        /// グラフの右で、中身が始まる位置
        func contentX(_ lanes: Int) -> CGFloat { Self.laneX(min(lanes, Self.maxLanes) - 1) + 13 }
        // 行の区切り線。グラフの線に重ならないよう、行の境目を通る線のすぐ右から引く
        if !selected {
            let start = contentX(graph.boundaryWidth(before: next))
            NSColor.separatorColor.setFill()
            NSRect(x: start, y: bounds.height - 1, width: bounds.width - start, height: 1).fill()
        }
        drawGraph(selected: selected)
        let right = bounds.width - 10 - Self.inset
        // 線は手元のブランチのものも通るので薄くしない。選択中は読みやすさを優先する
        if isRemoteOnly, !selected { NSGraphicsContext.current?.cgContext.setAlpha(0.45) }
        var x = contentX(graph.width)
        let line2 = 27 + Self.inset

        // グラフのすぐ右に、2 行分の高さのアバター
        let avatar: CGFloat = 30
        AvatarStore.shared.draw(commit, in: NSRect(x: x, y: ((bounds.height - avatar) / 2).rounded(), width: avatar, height: avatar))
        x += avatar + 8

        // 1 行目：件名。push・pull していないものは、右端に矢印。push していないものは目立たせる
        var subjectEnd = right
        if isRemoteOnly || isUnpushed {
            subjectEnd = drawArrow(isRemoteOnly ? "arrowshape.down.fill" : "arrowshape.up.fill", endingAt: right,
                                   color: isRemoteOnly ? secondary : primary) - 8
        }
        draw(commit.subject, in: NSRect(x: x, y: 6 + Self.inset, width: subjectEnd - x, height: 18),
             font: .style(.body, weight: .medium), color: primary)

        // 2 行目：左にラベル、右に日時と短い SHA。作者はアバターで示し、名前と正確な日時はツールチップと④に出す
        var end = right
        // 日時を出すかどうかは幅だけで決め、全部の行で同じにする
        if right - Self.dateWidth - avatar - 8 > 130 {
            let date = NSAttributedString(string: Self.text(of: ListedDate(commit.date)),
                                          attributes: [.font: NSFont.digits(.callout), .foregroundColor: secondary])
            let sha = NSAttributedString(string: commit.shortSHA, attributes: [.font: NSFont.code(.callout), .foregroundColor: secondary])
            let dateWidth = ceil(date.size().width), shaWidth = ceil(sha.size().width) + 10
            // ラベルが入りきらない行では、SHA を省く
            if right - shaWidth - dateWidth - 8 - x > labels.reduce(0, { $0 + min(Self.width(of: $1), 160) + 8 }) {
                sha.draw(at: NSPoint(x: right - shaWidth + 10, y: line2))
                end -= shaWidth
            }
            end -= dateWidth
            date.draw(at: NSPoint(x: end, y: line2))
        }
        for label in labels {
            guard end - x > 50 else { break }
            x += draw(label: label, x: x, y: line2, limit: min(160, end - x - 8), selected: selected) + 4
        }
    }

    /// Push / Pull ボタンと同じ矢印。左端の位置を返す
    private func drawArrow(_ name: String, endingAt end: CGFloat, color: NSColor) -> CGFloat {
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium).applying(.init(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return end }
        let rect = NSRect(x: (end - image.size.width).rounded(), y: (15 + Self.inset - image.size.height / 2).rounded(), width: image.size.width, height: image.size.height)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        return rect.minX
    }

    private func draw(_ text: String, in rect: NSRect, font: NSFont, color: NSColor) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private static func font(of label: RefLabel) -> NSFont { .style(.subheadline, weight: label.kind == .head ? .bold : .medium) }
    private static func textWidth(of label: RefLabel) -> CGFloat {
        ceil((label.name as NSString).size(withAttributes: [.font: font(of: label)]).width) + 2
    }
    /// 省略しないときのラベルの幅
    private static func width(of label: RefLabel) -> CGFloat { textWidth(of: label) + (label.kind == .head ? 8 : 13) }

    /// HEAD は塗りつぶし、ほかは色の点と文字だけにする
    private func draw(label: RefLabel, x: CGFloat, y: CGFloat, limit: CGFloat, selected: Bool) -> CGFloat {
        let isHead = label.kind == .head
        let font = Self.font(of: label), text = Self.textWidth(of: label)
        // 強調色の行の上では、塗りと点を白にする
        (selected ? .white : Palette.label(label.kind)).setFill()
        if isHead {
            let width = min(text + 8, limit)
            NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: 17), xRadius: 4, yRadius: 4).fill()
            draw(label.name, in: NSRect(x: x + 5, y: y + 1, width: width - 8, height: 15), font: font,
                 color: selected ? .selectedContentBackgroundColor : Palette.headText)
            return width + 2
        }
        let dot: CGFloat = 9, gap: CGFloat = 4, width = min(dot + gap + text, limit)
        NSBezierPath(ovalIn: NSRect(x: x, y: y + 4, width: dot, height: dot)).fill()
        draw(label.name, in: NSRect(x: x + dot + gap, y: y + 1, width: width - dot - gap, height: 15), font: font,
             color: selected ? .alternateSelectedControlTextColor : .labelColor)
        return width + 4  // 枠が無いので、隣のラベルとの間を広めにとる
    }

    /// a から b へ、色相の近いほうを回って変わる色。そのまま混ぜると、途中がくすむ
    private static func blend(_ a: NSColor, _ b: NSColor) -> NSGradient? {
        guard let a = a.usingColorSpace(.sRGB), let b = b.usingColorSpace(.sRGB) else { return nil }
        var turn = b.hueComponent - a.hueComponent
        if abs(turn) > 0.5 { turn -= turn > 0 ? 1 : -1 }
        // 青とオレンジのように反対側の色どうしだと、途中で緑や黄を通って虹のように見えるので、そのまま混ぜる
        if abs(turn) > 0.42 { return NSGradient(starting: a, ending: b) }
        return NSGradient(colors: stride(from: 0, through: 1, by: 0.125).map { (t: CGFloat) in
            func mix(_ x: CGFloat, _ y: CGFloat) -> CGFloat { x + (y - x) * t }
            let hue = (a.hueComponent + turn * t + 1).truncatingRemainder(dividingBy: 1)
            return NSColor(colorSpace: .sRGB, hue: hue, saturation: mix(a.saturationComponent, b.saturationComponent),
                           brightness: mix(a.brightnessComponent, b.brightnessComponent), alpha: 1)
        })
    }

    private func drawGraph(selected: Bool) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSRect(x: 0, y: 0, width: Self.laneX(Self.maxLanes - 1) + 5, height: bounds.height).clip()
        let mid = bounds.height / 2
        func x(_ lane: Int) -> CGFloat { Self.laneX(lane) }
        // 上流にだけあるコミットの枝は、手元の枝と取り違えないよう色を分ける
        func color(_ lane: Int, _ isMarked: Bool) -> NSColor {
            selected ? .white : isMarked ? Palette.remoteBranch : Palette.branches[lane % Palette.branches.count]
        }
        let dot: CGFloat = 4
        func curve(_ from: Int, _ to: Int, _ y1: CGFloat, _ y2: CGFloat) -> NSBezierPath {
            let path = NSBezierPath()
            path.lineWidth = 2  // 端数の幅だと縁がぼけて、同じ色の丸より暗く見える
            path.move(to: NSPoint(x: x(from), y: y1))
            path.curve(to: NSPoint(x: x(to), y: y2), controlPoint1: NSPoint(x: x(from), y: (y1 + y2) / 2),
                       controlPoint2: NSPoint(x: x(to), y: (y1 + y2) / 2))
            return path
        }
        /// y1 から y2 までの間で、a から b へ色を変えながら描く
        func stroke(_ path: NSBezierPath, _ a: NSColor, _ b: NSColor, _ y1: CGFloat, _ y2: CGFloat) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSBezierPath(cgPath: path.cgPath.copy(strokingWithWidth: path.lineWidth, lineCap: .butt, lineJoin: .round, miterLimit: 10)).addClip()
            Self.blend(a, b)?.draw(from: NSPoint(x: 0, y: y1), to: NSPoint(x: 0, y: y2),
                                   options: [.drawsBeforeStartingLocation, .drawsAfterEndingLocation])
        }
        func line(_ s: GraphRow.Segment, _ y1: CGFloat, _ y2: CGFloat) {
            let path = curve(s.from, s.to, y1, y2)
            guard s.from != s.to, !s.isMarked, !selected else {
                color(max(s.from, s.to), s.isMarked).setStroke()
                return path.stroke()
            }
            // 枝が分かれるところと合流するところ。両端の線と重なる間は、その線と同じ色にしておく
            let margin = (y2 - y1) * 0.2
            stroke(path, color(s.from, false), color(s.to, false), y1 + margin, y2 - margin)
        }
        /// 上の行の中央から下の行の中央まで、1 行ぶんを使って曲げながら、枝の色から合流先の色へ変える。
        /// 2 つの行がそれぞれ同じ線を描き、自分の行に入る分だけが見える
        func merge(_ m: GraphRow.Merge, from start: CGFloat, beside lines: [GraphRow.Segment]) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            bounds.clip()
            let isShared = lines.contains { $0.from == m.to && $0.to == m.to && !$0.isMarked }
            if isShared {
                // 合流先の線と重なる分は描かない。二重に塗ると、そこだけ濃くなる
                let outside = NSBezierPath(rect: bounds)
                outside.appendRect(NSRect(x: x(m.to) - 1, y: 0, width: 2, height: bounds.height))
                outside.windingRule = .evenOdd
                outside.addClip()
            }
            let path = curve(m.from, m.to, start, start + bounds.height)
            // 丸に隠れる分は除く。合流先の線があるときは、触れる前（全体の 0.72）までに変わりきらないと、色が飛んで見える
            let end = isShared ? bounds.height * 0.72 : bounds.height - dot
            stroke(path, color(m.to, true), color(m.to, false), start + dot, start + end)
        }
        let above = previous?.merges(into: graph) ?? []
        let below = next.map(graph.merges(into:)) ?? []
        for var s in graph.top {
            if s.isMarked, above.contains(where: { $0.via == s.from }) {
                // 合流の線が代わりになる。ただし、手元の線も同じところを通っていれば、その線として残す
                guard previous?.bottom.contains(where: { $0.to == s.from && !$0.isMarked }) == true else { continue }
                s.isMarked = false
            }
            line(s, 0, mid)
        }
        for s in graph.bottom where !(s.isMarked && below.contains { $0.from == s.from && $0.via == s.to }) {
            line(s, mid, bounds.height)
        }
        for m in above { merge(m, from: -mid, beside: graph.top) }
        for m in below { merge(m, from: mid, beside: graph.bottom) }
        color(graph.lane, graph.isMarked).setFill()
        NSBezierPath(ovalIn: NSRect(x: x(graph.lane) - dot, y: mid - dot, width: dot * 2, height: dot * 2)).fill()
    }
}
