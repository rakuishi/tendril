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
        addBarBackground()
        Self.current = self
    }
    required init?(coder: NSCoder) { fatalError() }

    private func add(_ view: some View, minimum: CGFloat, priority: Float) {
        let host = NSHostingController(rootView: view)
        host.sizingOptions = []
        // ①は標準のサイドバーにする。上まで伸ばすことと、フルスクリーンでバーが①を避けることは、macOS に任せる
        let item = splitViewItems.isEmpty ? NSSplitViewItem(sidebarWithViewController: host) : NSSplitViewItem(viewController: host)
        item.maximumThickness = NSSplitViewItem.unspecifiedDimension
        item.minimumThickness = minimum
        item.canCollapse = false
        item.canCollapseFromWindowResize = false
        item.holdingPriority = NSLayoutConstraint.Priority(priority)
        addSplitViewItem(item)
    }

    /// ペインの境目の縦線がバーの中に出ないよう、②から右のバーの後ろを 1 枚で塗る
    private func addBarBackground() {
        let bar = PassThroughHost(rootView: BarBackground())
        bar.sizingOptions = []
        bar.safeAreaRegions = []
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: splitViewItems[1].viewController.view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.topAnchor.constraint(equalTo: view.topAnchor),
            bar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard splitViewItems.count > 1 else { return }
        let side = splitViewItems[1].viewController.view
        let x = side.convert(side.bounds, to: view).minX, width = view.bounds.width - x
        // 配置の途中で題を描き直さない
        DispatchQueue.main.async { BarSpace.shared.update(barWidth: width) }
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
        // 題名を②の左端から始める標準の区切り。SwiftUI のツールバーには足す方法が無い
        if let toolbar = view.window?.toolbar, !toolbar.items.contains(where: { $0.itemIdentifier == .sidebarTrackingSeparator }) {
            toolbar.insertItem(withItemIdentifier: .sidebarTrackingSeparator, at: 0)
        }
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
        guard AppModel.shared.sidebarItem == .changes, let responder = view.window?.firstResponder,
              !(responder is NSText) else { return false }
        if let focused = responder as? NSView, focused.isDescendant(of: splitViewItems[3].viewController.view) { return false }
        AppModel.shared.select(files: Set(AppModel.shared.files.map(\.path)))
        focusPane(2)
        return true
    }
}

private struct BarBackground: View {
    var body: some View {
        Color(nsColor: .windowBackgroundColor).overlay(alignment: .bottom) { Divider() }
    }
}

/// バーは見せるだけ。クリックやドラッグは、下のものに通す
private final class PassThroughHost<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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
