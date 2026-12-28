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
                Button("Open in Finder") { if let path = model.worktreePath { model.revealInFinder(path) } }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button("Open in Terminal") { if let path = model.worktreePath { model.open(path, with: model.terminalApp) } }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Open in Editor") { if let path = model.worktreePath { model.open(path, with: model.editorApp) } }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                Divider()
                Button("Pin / Unpin") { if let repo = model.repository { model.togglePin(repo) } }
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
            .ignoresSafeArea(edges: .bottom)
            // 上のバーと中身が同じ色で続いて見えるので、境目に線を引く
            .overlay(alignment: .top) { Divider() }
            .frame(minWidth: 900, minHeight: 480)
            .navigationTitle(model.repository?.name ?? "Tendril")
            .navigationSubtitle(subtitle)
            .toolbar {
                RemoteToolbar(model: model)
            }
            .alert(model.failure?.title ?? "", isPresented: Binding(
                get: { model.failure != nil }, set: { if !$0 { model.failure = nil } }), presenting: model.failure) { failure in
                Button("OK") {}
                if failure.offersTerminal, let path = model.worktreePath {
                    Button("Open in Terminal") { model.open(path, with: model.terminalApp) }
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
            .overlay(alignment: .bottom) {
                if let toast = model.toast {
                    Text(toast).font(.callout).padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.regularMaterial, in: Capsule())
                        .overlay { Capsule().strokeBorder(.separator) }
                        .padding(.bottom, 20).allowsHitTesting(false).transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.2), value: model.toast)
    }
}

extension MainView {
    /// 今のブランチと、つながっているリモートのブランチ
    private var subtitle: String {
        guard let head = model.refs.locals.first(where: \.isHead) else { return model.worktree?.title ?? "" }
        guard let upstream = head.upstream else { return "\(head.name) → None" }
        return "\(head.name) → " + (head.isUpstreamGone ? String(localized: "\(upstream) (deleted on remote)") : upstream)
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Root Folders") {
                ForEach(model.roots, id: \.self) { root in
                    HStack {
                        Text((root as NSString).abbreviatingWithTildeInPath)
                        Spacer()
                        Button("Remove", systemImage: "minus.circle") { model.roots.removeAll { $0 == root }; model.rescan() }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
                Button("Add Folder…", action: addRoot)
                Stepper("Search depth: \(model.scanDepth) levels", value: $model.scanDepth, in: 1...5)
                    .onChange(of: model.scanDepth) { model.rescan() }
            }
            Section {
                Picker("Fetch automatically", selection: $model.fetchInterval) {
                    Text("Off").tag(0)
                    ForEach([1, 5, 15, 30, 60], id: \.self) { Text("Every \($0) min").tag($0) }
                }
            } footer: {
                Text("Only fetches the repository you have selected.")
            }
            Section {
                LabeledContent("Create Worktrees in") {
                    Text(verbatim: model.worktreeFolder.isEmpty ? String(localized: "Next to the repository") : (model.worktreeFolder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                    if !model.worktreeFolder.isEmpty { Button("Reset") { model.worktreeFolder = "" } }
                    Button("Choose…") { if let path = chooseFolder() { model.worktreeFolder = path } }
                }
            } footer: {
                Text(verbatim: model.worktreeFolder.isEmpty ? "<repo>.worktrees/<branch>" : "\((model.worktreeFolder as NSString).abbreviatingWithTildeInPath)/<repo>/<branch>")
            }
            Section {
                TextField("Editor", text: $model.editorApp)
                TextField("Terminal", text: $model.terminalApp)
                TextField("Path to git", text: $model.gitPath)
                TextField("Path to gh", text: $model.ghPath)
            } header: {
                Text("External Apps")
            } footer: {
                Text("Shows pull requests and checks when gh is signed in. To sign in, run “gh auth login” in Terminal.")
            }
            Section {
                Toggle("Get author avatars from GitHub", isOn: Bindable(AvatarStore.shared).isEnabled)
            } footer: {
                Text("Only the repository name is sent to GitHub. Email addresses are never sent.")
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 640)
    }

    private func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func addRoot() {
        guard let path = chooseFolder(), !model.roots.contains(path) else { return }
        model.roots.append(path)
        model.rescan()
    }
}
