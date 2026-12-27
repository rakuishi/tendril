import SwiftUI

/// 4 ペインの土台。幅は自動で保存される。
struct PaneSplitView: NSViewControllerRepresentable {
    let model: AppModel
    func makeNSViewController(context: Context) -> PaneController { PaneController(model: model) }
    func updateNSViewController(_ controller: PaneController, context: Context) {}
}

final class PaneController: NSSplitViewController {
    static weak var current: PaneController?
    private static let autosaveName = "TendrilPanes"
    private var needsInitialWidths = false

    init(model: AppModel) {
        super.init(nibName: nil, bundle: nil)
        splitView = PaneSplit()
        needsInitialWidths = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(Self.autosaveName)") == nil
        add(WorkspaceList().environment(model), minimum: 170, priority: 260)
        add(SidebarList().environment(model), minimum: 170, priority: 259)
        add(HistoryPane().environment(model), minimum: 240, priority: 258)
        add(DiffPane().environment(model), minimum: 280, priority: 250)
        splitView.isVertical = true
        splitView.dividerStyle = .thin
        splitView.identifier = NSUserInterfaceItemIdentifier(Self.autosaveName)
        splitView.autosaveName = Self.autosaveName
        Self.current = self
    }
    required init?(coder: NSCoder) { fatalError() }

    private func add(_ view: some View, minimum: CGFloat, priority: Float) {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        let item = NSSplitViewItem(viewController: host)
        item.minimumThickness = minimum
        item.canCollapse = false
        item.holdingPriority = NSLayoutConstraint.Priority(priority)
        addSplitViewItem(item)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard needsInitialWidths, view.bounds.width > 860 else { return }
        needsInitialWidths = false
        DispatchQueue.main.async { [self] in
            for (index, x) in [220.0, 440, 800].enumerated() { splitView.setPosition(x, ofDividerAt: index) }
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        DispatchQueue.main.async { self.focusPane(0) }
    }

    func focusPane(_ index: Int) {
        guard splitViewItems.indices.contains(index) else { return }
        let pane = splitViewItems[index].viewController.view
        let target: NSView? = index < 2 ? Self.first(KeyCatcherView.self, in: pane) : Self.first(NSTableView.self, in: pane)
        if let target { view.window?.makeFirstResponder(target) }
    }

    /// ③の上にあるコミットの入力欄へ移る
    func focusMessage(_ field: MessageEditor.Field) {
        func find(in view: NSView) -> MessageTextView? {
            if let found = view as? MessageTextView { return found.field == field ? found : nil }
            return view.subviews.lazy.compactMap(find).first
        }
        if let target = find(in: splitViewItems[2].viewController.view) { view.window?.makeFirstResponder(target) }
    }

    /// コミットすると④の差分が消えることがあるので、④にいたら③へ戻る
    func leaveDiff() {
        guard let focused = view.window?.firstResponder as? NSView,
              focused.isDescendant(of: splitViewItems[3].viewController.view) else { return }
        focusPane(2)
    }

    /// 見ていたブランチや Stash が消えると③の中身が入れ替わるので、③④にいたら②へ戻る
    func leaveHistory() {
        guard let focused = view.window?.firstResponder as? NSView,
              splitViewItems[2...].contains(where: { focused.isDescendant(of: $0.viewController.view) }) else { return }
        focusPane(1)
    }

    func table(inPane index: Int) -> NSTableView? {
        Self.first(NSTableView.self, in: splitViewItems[index].viewController.view)
    }

    private static func first<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let found = view as? T { return found }
        for child in view.subviews { if let found = first(type, in: child) { return found } }
        return nil
    }

    /// ⌘A：文字の入力中と④では普通の「すべてを選択」、それ以外では③のファイルをすべて選ぶ
    fileprivate func handleSelectAll() -> Bool {
        guard AppModel.shared.sidebarItem == .workingCopy, let responder = view.window?.firstResponder,
              !(responder is NSText) else { return false }
        if let focused = responder as? NSView, focused.isDescendant(of: splitViewItems[3].viewController.view) { return false }
        AppModel.shared.select(files: Set(AppModel.shared.files.map(\.path)))
        focusPane(2)
        return true
    }
}

/// メニューの「すべてを選択」より先に ⌘A を受け取るための分割ビュー
private final class PaneSplit: NSSplitView {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.charactersIgnoringModifiers == "a",
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           PaneController.current?.handleSelectAll() == true { return true }
        return super.performKeyEquivalent(with: event)
    }
}
