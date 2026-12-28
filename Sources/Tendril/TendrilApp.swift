import SwiftUI
import TendrilCore

@main
struct TendrilApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("Tendril", id: "main") {
            MainView().environment(model)
        }
        .defaultSize(width: 1360, height: 820)
        .commands {
            CommandGroup(replacing: .undoRedo) {
                Button("Undo") { model.undoFromMenu(.undo) }.keyboardShortcut("z")
                Button("Redo") { model.undoFromMenu(.redo) }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(after: .toolbar) {
                Button("Reload and Fetch") { model.reload() }.keyboardShortcut("r")
                Divider()
                Button("Go to Workspaces") { PaneController.current?.focusPane(0) }.keyboardShortcut("1")
                Button("Go to Branches") { PaneController.current?.focusPane(1) }.keyboardShortcut("2")
                // 3 つ目のペインは、Changes を選んでいるとファイルの一覧に変わる
                Button(model.sidebarItem == .changes ? "Go to Changed Files" : "Go to Commits") { PaneController.current?.focusPane(2) }
                    .keyboardShortcut("3")
                Button("Go to Diff") { PaneController.current?.focusPane(3) }.keyboardShortcut("4")
                Divider()
            }
            CommandGroup(replacing: .printItem) {}
            CommandMenu("Workspace") {
                Button("Open in Finder") { if let path = model.selectedWorktreePath { model.revealInFinder(path) } }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Open in Terminal") { if let path = model.selectedWorktreePath { model.openInTerminal(path) } }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Divider()
                Button(model.repository.map { model.pinned.contains($0.path) } == true ? "Remove from Top" : "Keep at Top") { if let repo = model.repository { model.togglePin(repo) } }
                Picker("Sort By", selection: Bindable(model).order) {
                    ForEach(RepositoryOrder.allCases, id: \.self) { Text($0.title) }
                }
                Divider()
                Button("Stage / Unstage All") { model.toggleAllFiles() }
                Button("Stop Fetch / Pull / Push") { model.stopRemoteAction() }
                    .keyboardShortcut(".").disabled(model.remoteAction == nil)
            }
        }
        Settings { SettingsView().environment(model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        Task.detached(priority: .utility) { BackupFolder.removeLeftovers() }
        AppModel.shared.rescan()
        AppModel.shared.startBackgroundFetch()
        AppModel.shared.loadAccount()
        // 途中でやめたドラッグの中身を、次のドラッグに持ち越さない
        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            AppModel.shared.dragged = nil
            DropTip.shared.hide()
            return event
        }
        // 末尾の区切り線は隠される。あとから macOS がフルスクリーンの項目を足しても隠れたままなので、表示し直す
        NotificationCenter.default.addObserver(forName: NSMenu.didAddItemNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let object = note.object
            guard let index = note.userInfo?["NSMenuItemIndex"] as? Int else { return }
            MainActor.assumeIsolated {
                guard index > 0, let menu = object as? NSMenu, let item = menu.item(at: index),
                      item.action == #selector(NSWindow.toggleFullScreen(_:)),
                      let line = menu.item(at: index - 1), line.isSeparatorItem else { return }
                line.isHidden = true
                line.isHidden = false
            }
        }
        #if DEBUG
        Snapshot.runIfRequested()
        #endif
    }
    func applicationWillBecomeActive(_ notification: Notification) {
        if !AppModel.shared.repositories.isEmpty { AppModel.shared.rescan() }
        AppModel.shared.loadAccount()
    }
    func applicationWillTerminate(_ notification: Notification) { BackupFolder.removeAll() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var stashName = ""

    var body: some View {
        PaneSplitView(model: model)
            // ①を信号機の高さまで伸ばす
            .ignoresSafeArea()
            .frame(minWidth: 900, minHeight: 480)
            .navigationTitle(model.repository?.name ?? "Tendril")
            .navigationSubtitle(model.windowSubtitle)
            // 標準の題は文字の大きさを変えられないので、隠して自前のものを出す。名前はウインドウメニューなどに使われる
            .toolbar(removing: .title)
            .toolbar {
                TitleItem(model: model)
                RemoteToolbar(model: model)
            }
            .alert(model.failure?.title ?? "", isPresented: Binding(
                get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }), presenting: model.failure) { failure in
                Button("OK") {}
                if failure.offersTerminal, let path = model.worktreePath {
                    Button("Open in Terminal") { model.openInTerminal(path) }
                }
            } message: { Text($0.message) }
            .alert(model.confirmation?.title ?? "", isPresented: Binding(
                get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }), presenting: model.confirmation) { item in
                Button(item.button, role: item.isDestructive ? .destructive : nil, action: item.action)
                if let alternative = item.alternative { Button(alternative.button, role: item.isAlternativeDestructive ? .destructive : nil, action: alternative.action) }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
            .alert("Stash Changes", isPresented: Bindable(model).isNamingStash) {
                TextField("Name (optional)", text: $stashName)
                Button("Stash") { model.stashChanges(message: stashName) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Saves all changes, including new files, and goes back to the last commit.") }
            .sheet(item: Bindable(model).newBranch) { NewBranchSheet(request: $0) }
            .onChange(of: model.isNamingStash) { if model.isNamingStash { stashName = "" } }
            .overlay(alignment: .top) { if let toast = model.toast { ToastView(toast: toast).padding(.top, 10) } }
            .animation(.easeOut(duration: 0.2), value: model.toast)
    }
}

extension AppModel {
    /// 今のブランチと、つながっているリモートのブランチ
    var windowSubtitle: String { headTitle.branch + headTitle.upstream }

    var headTitle: (branch: String, upstream: String) {
        guard let head = refs.locals.first(where: \.isHead) else { return (worktree?.title ?? "", "") }
        guard let upstream = head.upstream else { return (head.name, " → None") }
        return (head.name, " → " + (head.isUpstreamGone ? String(localized: "\(upstream) (deleted on remote)") : upstream))
    }
}

/// 題に使える幅。題が長いと、macOS は題を省かずにボタンのほうを畳むので、先に抑える
@MainActor @Observable
final class BarSpace {
    static let shared = BarSpace()
    /// 再読み込み・Pull・Push が並ぶ幅。数字が付いたときと、⌥ で Force Push になったときも入る
    private static let buttonsWidth: CGFloat = 300
    private(set) var titleWidth: CGFloat = 400

    func update(barWidth: CGFloat) {
        let width = max(80, (barWidth - Self.buttonsWidth).rounded())
        if width != titleWidth { titleWidth = width }
    }
}

/// 中身の幅のまま出し、上限を超えるときだけ縮める。frame(maxWidth:) は、ツールバーの中では文字を省かない
private struct WidthLimit: ViewModifier {
    let width: CGFloat
    func body(content: Content) -> some View { Limited(width: width) { content } }

    private struct Limited: Layout {
        let width: CGFloat
        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)) ?? .zero
        }
        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// バーの左端に 1 行で出す、リポジトリ名と今のブランチ
private struct TitleItem: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        if #available(macOS 26, *) {
            ToolbarItem(placement: .navigation) { TitleLabel(model: model) }.sharedBackgroundVisibility(.hidden)
            // ボタンを右端に寄せる
            ToolbarSpacer(.flexible)
        } else {
            ToolbarItem(placement: .navigation) { TitleLabel(model: model) }
            ToolbarItem { Spacer() }
        }
    }
}

private struct TitleLabel: View {
    let model: AppModel

    var body: some View {
        let name = model.repository?.name ?? "Tendril", head = model.headTitle
        HStack(spacing: 12) {
            Text(verbatim: name).fontWeight(.semibold).layoutPriority(1)
            // 狭いときは、上流のほうから省く
            Text(AttributedString(head.branch) + AttributedString(head.upstream, attributes: AttributeContainer().foregroundColor(.secondary)))
        }
        .font(.title3).lineLimit(1).truncationMode(.tail)
        .padding(.leading, 12)
        .modifier(WidthLimit(width: BarSpace.shared.titleWidth))
        .help(name + "\n" + model.windowSubtitle)
        .accessibilityElement(children: .combine)
    }
}
