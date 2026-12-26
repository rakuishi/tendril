import SwiftUI
import TendrilCore

/// 履歴の表。行数が多いので NSTableView で描く。
struct CommitTable: NSViewRepresentable {
    let commits: [Commit]
    let graph: [GraphRow]
    let labels: [String: [RefLabel]]
    let selection: String?
    let avatarVersion: Int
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
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.setAccessibilityLabel(String(localized: "Commits"))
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
        if !coordinator.isLoaded || old.commits != commits || old.labels != labels {
            coordinator.isLoaded = true
            table.reloadData()
        } else if old.avatarVersion != avatarVersion {
            table.enumerateAvailableRowViews { row, _ in
                (row.view(atColumn: 0) as? CommitCell)?.needsDisplay = true
            }
        }
        let row = commits.firstIndex { $0.sha == selection }
        if table.selectedRow != (row ?? -1) {
            if let row {
                table.selectRowIndexes([row], byExtendingSelection: false)
                table.scrollRowToVisible(row)
            } else {
                table.deselectAll(nil)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: CommitTable
        var isUpdating = false
        var isLoaded = false
        init(_ parent: CommitTable) { self.parent = parent }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.commits.count }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            let id = NSUserInterfaceItemIdentifier("cell")
            let cell = tableView.makeView(withIdentifier: id, owner: nil) as? CommitCell ?? CommitCell()
            cell.identifier = id
            let commit = parent.commits[row]
            cell.configure(commit: commit, graph: parent.graph[row], labels: parent.labels[commit.sha] ?? [])
            if row >= parent.commits.count - 30 {
                DispatchQueue.main.async { self.parent.onReachEnd() }
            }
            return cell
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table = notification.object as? NSTableView, table.selectedRow >= 0 else { return }
            parent.onSelect(parent.commits[table.selectedRow].sha)
        }
    }
}

/// ← → で隣のペインへ移れる表（③④）
class PaneTableView: NSTableView {
    var pane = 0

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
    private static let laneWidth: CGFloat = 12
    private static let maxLanes = 10
    private static let colors: [NSColor] = [.systemBlue, .systemGreen, .systemOrange, .systemPurple, .systemPink, .systemTeal]
    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.dateFormat = "yyyy/MM/dd HH:mm"
        return f
    }()

    private var commit: Commit?
    private var graph = GraphRow()
    private var labels: [RefLabel] = []

    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { needsDisplay = true } }

    func configure(commit: Commit, graph: GraphRow, labels: [RefLabel]) {
        self.commit = commit
        self.graph = graph
        self.labels = labels
        let date = Self.dateFormatter.string(from: commit.date)
        toolTip = "\(commit.subject)\n\(commit.author)　\(date)\n\(commit.sha)"
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityValue("\(commit.subject), \(commit.author), \(date)")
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

        drawGraph(selected: selected)
        var x = CGFloat(min(graph.width, Self.maxLanes)) * Self.laneWidth + 10 + Self.inset
        drawAvatar(of: commit, in: NSRect(x: x, y: (bounds.height - 30) / 2, width: 30, height: 30))
        x += 38
        let right = bounds.width - 10 - Self.inset
        let line2 = 27 + Self.inset

        let date = NSAttributedString(string: Self.dateFormatter.string(from: commit.date),
                                      attributes: [.font: NSFont.digits(.callout), .foregroundColor: secondary])
        let sha = NSAttributedString(string: commit.shortSHA,
                                     attributes: [.font: NSFont.code(.callout), .foregroundColor: secondary])
        let info = x
        for label in labels {
            guard right - x > 90 else { break }
            x += draw(label: label, x: x, limit: min(160, right - x - 60), selected: selected) + 4
        }
        draw(commit.subject, in: NSRect(x: x, y: 6 + Self.inset, width: right - x, height: 18), font: .style(.body), color: primary)

        var end = right - sha.size().width
        sha.draw(at: NSPoint(x: end, y: line2))
        if end - date.size().width - 10 > info + 50 {
            end -= date.size().width + 10
            date.draw(at: NSPoint(x: end, y: line2))
        }
        draw(commit.author, in: NSRect(x: info, y: line2, width: end - info - 8, height: 17), font: .style(.callout), color: secondary)
    }

    private func draw(_ text: String, in rect: NSRect, font: NSFont, color: NSColor) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }

    private func draw(label: RefLabel, x: CGFloat, limit: CGFloat, selected: Bool) -> CGFloat {
        let color: NSColor = switch label.kind {
        case .head: .controlAccentColor
        case .local: .systemGreen
        case .remote: .systemGray
        case .tag: .systemOrange
        }
        let font = NSFont.style(.subheadline, weight: label.kind == .head ? .bold : .medium)
        let width = min(ceil((label.name as NSString).size(withAttributes: [.font: font]).width) + 10, limit)
        let rect = NSRect(x: x, y: 6 + Self.inset, width: width, height: 17)
        let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
        (selected ? NSColor.white.withAlphaComponent(0.25) : color.withAlphaComponent(0.2)).setFill()
        path.fill()
        draw(label.name, in: NSRect(x: x + 5, y: 7 + Self.inset, width: width - 8, height: 15), font: font,
             color: selected ? .alternateSelectedControlTextColor : .labelColor)
        return width
    }

    private func drawAvatar(of commit: Commit, in rect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSBezierPath(ovalIn: rect).addClip()
        if let image = AvatarStore.shared.image(for: commit.email) {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        // 同じ人はいつも同じ色になるよう、メールアドレスから色を決める
        let seed = commit.email.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }
        Self.colors[seed % Self.colors.count].withAlphaComponent(0.75).setFill()
        rect.fill()
        let initial = commit.author.prefix(1).uppercased() as NSString
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.style(.body, weight: .semibold), .foregroundColor: NSColor.white]
        let size = initial.size(withAttributes: attributes)
        initial.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }

    private func drawGraph(selected: Bool) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSRect(x: 0, y: 0, width: CGFloat(Self.maxLanes) * Self.laneWidth + 6 + Self.inset, height: bounds.height).clip()
        let mid = bounds.height / 2
        func x(_ lane: Int) -> CGFloat { CGFloat(lane) * Self.laneWidth + 11 + Self.inset }
        func color(_ lane: Int) -> NSColor { selected ? .white : Self.colors[lane % Self.colors.count] }
        func line(_ s: GraphRow.Segment, _ y1: CGFloat, _ y2: CGFloat) {
            let path = NSBezierPath()
            path.lineWidth = 1.5
            path.move(to: NSPoint(x: x(s.from), y: y1))
            path.curve(to: NSPoint(x: x(s.to), y: y2), controlPoint1: NSPoint(x: x(s.from), y: (y1 + y2) / 2),
                       controlPoint2: NSPoint(x: x(s.to), y: (y1 + y2) / 2))
            color(max(s.from, s.to)).setStroke()
            path.stroke()
        }
        for s in graph.top { line(s, 0, mid) }
        for s in graph.bottom { line(s, mid, bounds.height) }
        color(graph.lane).setFill()
        NSBezierPath(ovalIn: NSRect(x: x(graph.lane) - 4, y: mid - 4, width: 8, height: 8)).fill()
    }
}
