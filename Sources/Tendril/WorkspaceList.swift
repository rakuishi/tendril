import SwiftUI
import TendrilCore

/// ① 作業場所の一覧。メインと Worktree を区別せず、リポジトリ名とブランチ名の 2 行で並べる
struct WorkspaceList: View {
    @Environment(AppModel.self) private var model

    private var nodes: [OutlineNavigator<String>.Node] {
        model.visibleRepositories.flatMap(\.worktrees).filter { !$0.isMissing }.map { .item($0.path) }
    }

    var body: some View {
        SidebarScroll(pane: 0, nodes: { nodes }, selection: { model.worktreePath }, collapsed: .constant([]),
                      onSelect: { model.select(worktree: $0) }) {
            ForEach(model.visibleRepositories) { repo in
                ForEach(repo.worktrees) { row($0, in: repo) }
            }
        }
        .overlay {
            if model.repositories.isEmpty {
                if model.isScanning { ProgressView() }
                else { EmptyLabel(String(localized: "No repositories found.\nAdd a folder in Settings (⌘,).")) }
            }
        }
    }

    private func row(_ tree: Worktree, in repo: Repository) -> some View {
        let status = model.statuses[tree.path]
        let isPinned = model.pinned.contains(repo.path)
        return SidebarRow(icon: tree.isMain ? "folder" : "square.on.square", title: repo.name, detail: tree.title,
                          isSelected: tree.path == model.worktreePath, isDisabled: tree.isMissing,
                          action: { model.select(worktree: tree.path) }) {
            if isPinned, tree.path == repo.worktrees.first?.path { Image(systemName: "pin.fill").imageScale(.small).accessibilityLabel("Pinned") }
            if let status {
                AheadBehind(ahead: status.ahead, behind: status.behind)
                if status.isDirty {
                    DirtyDot()
                }
            }
        }
        .id(tree.path)
        .dropTarget(model: model, isEnabled: model.canDrop(on: repo)) { model.dropOnWorkspace($0) }
        .help(tree.isMissing ? String(localized: "Folder not found: \(tree.path)") : "\(repo.name) / \(tree.title)\n\(tree.path)")
        .contextMenu {
            Button("Open in Finder") { model.revealInFinder(tree.path) }
            Button("Open in Terminal") { model.open(tree.path, with: model.terminalApp) }
            Button("Open in Editor") { model.open(tree.path, with: model.editorApp) }
            Divider()
            Button(isPinned ? String(localized: "Unpin") : String(localized: "Pin")) { model.togglePin(repo) }
            Picker("Sort By", selection: Bindable(model).order) {
                ForEach(RepositoryOrder.allCases, id: \.self) { Text($0.title) }
            }
            if model.canDelete(tree, in: repo) {
                Divider()
                Button(tree.isMissing ? "Remove from List…" : "Delete Worktree…", role: .destructive) { model.confirmDelete(tree, in: repo) }
            }
        }
    }
}
