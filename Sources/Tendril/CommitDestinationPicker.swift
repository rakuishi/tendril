import SwiftUI
import TendrilCore

/// 新規 Commit、Amend、Fixup のどれにするかを選ぶプルダウン。
/// 件名の右に SHA を出し、選んだ件名の長さに合わせて幅を変えるため、AppKit の部品を使う
struct CommitDestinationPicker: NSViewRepresentable {
    let targets: CommitTargets
    let unpushed: Set<String>
    let selection: CommitDestination
    let font: NSFont
    let isEnabled: Bool
    let onSelect: (CommitDestination) -> Void

    private static let maxFixups = 20

    @MainActor final class Coordinator: NSObject {
        var destinations: [CommitDestination] = []
        var titles: [String] = []
        var onSelect: (CommitDestination) -> Void = { _ in }
        @objc func choose(_ button: NSPopUpButton) {
            guard destinations.indices.contains(button.indexOfSelectedItem) else { return }
            onSelect(destinations[button.indexOfSelectedItem])
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        button.menu?.autoenablesItems = false
        (button.cell as? NSPopUpButtonCell)?.lineBreakMode = .byTruncatingTail
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setAccessibilityLabel(String(localized: "Where to put the staged changes"))
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.onSelect = onSelect
        button.font = font
        button.isEnabled = isEnabled
        var rows: [(destination: CommitDestination?, title: String, commit: Commit?)] = [(.new, String(localized: "New Commit"), nil)]
        if let last = targets.last {
            rows.append((nil, "", nil))
            rows.append((.amend, "Amend: " + last.subject, last))
        }
        var fixups = Array(targets.fixups.prefix(Self.maxFixups))
        // 履歴の右クリックでは、もっと古いものも選べる
        if case .fixup(let sha) = selection, !fixups.contains(where: { $0.sha == sha }) { fixups += targets.fixups.filter { $0.sha == sha } }
        rows += fixups.map { (.fixup($0.sha), "Fixup: " + $0.subject, $0) }

        let titles = rows.map { $0.title + ($0.commit.map { "\($0.sha)\(unpushed.contains($0.sha))" } ?? "") }
        if coordinator.titles != titles {
            coordinator.titles = titles
            coordinator.destinations = rows.map { $0.destination ?? .new }
            button.menu?.items = rows.map { row in
                guard row.destination != nil else { return .separator() }
                let item = NSMenuItem(title: row.title.count > 60 ? row.title.prefix(59) + "…" : row.title, action: nil, keyEquivalent: "")
                item.toolTip = row.title.count > 60 ? row.commit?.subject : nil
                if let commit = row.commit { item.badge = NSMenuItemBadge(string: (unpushed.contains(commit.sha) ? "↑ " : "") + commit.shortSHA) }
                return item
            }
        }
        if let index = rows.firstIndex(where: { $0.destination == selection }), button.indexOfSelectedItem != index { button.selectItem(at: index) }
        button.toolTip = switch selection {
        case .new: nil
        case .amend: String(localized: "Replace the last commit with the staged changes and this message")
        case .fixup: String(localized: "Adds the staged changes as a fixup. You can combine it with this commit when you push.")
        }
        button.invalidateIntrinsicContentSize()
    }

    /// ふつうの NSPopUpButton は一番長い項目の幅になるので、選んでいる項目に合わせる
    func sizeThatFits(_ proposal: ProposedViewSize, nsView button: NSPopUpButton, context: Context) -> CGSize? {
        let text = ((button.titleOfSelectedItem ?? "") as NSString).size(withAttributes: [.font: font]).width
        let width = ceil(text) + 40
        return CGSize(width: min(width, max(proposal.width ?? width, 60)), height: button.intrinsicContentSize.height)
    }
}
