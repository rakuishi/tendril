import SwiftUI
import TendrilCore

/// ① 作業場所の一覧
struct WorkspaceList: View {
    @Environment(AppModel.self) private var model

    private var nodes: [OutlineNavigator<String>.Node] {
        model.visibleRepositories.flatMap { repo -> [OutlineNavigator<String>.Node] in
            let isOpen = !model.collapsed.contains(repo.path)
            let children = isOpen ? repo.worktrees.filter { !$0.isMissing } : []
            return [.header(repo.path, isOpen: isOpen)] + children.map { .item($0.path, parent: repo.path) }
        }
    }

    var body: some View {
        @Bindable var model = model
        SidebarScroll(pane: 0, nodes: { nodes }, selection: { model.worktreePath }, collapsed: $model.collapsed,
                      onSelect: { model.select(worktree: $0) }) {
            ForEach(model.visibleRepositories) { repo in
                SidebarHeader(key: repo.path, title: repo.name, isExpanded: expansion($model.collapsed, repo.path)) {
                    if model.pinned.contains(repo.path) { Image(systemName: "pin.fill").font(.subheadline).imageScale(.small) }
                }
                .contextMenu {
                    Button(model.pinned.contains(repo.path) ? String(localized: "Unpin") : String(localized: "Pin")) {
                        model.togglePin(repo)
                    }
                    Picker("Sort By", selection: $model.order) {
                        ForEach(RepositoryOrder.allCases, id: \.self) { Text($0.title) }
                    }
                }
                .padding(.top, repo.id == model.visibleRepositories.first?.id ? 0 : 4)
                if !model.collapsed.contains(repo.path) {
                    ForEach(repo.worktrees) { row($0) }
                }
            }
        }
        .overlay {
            if model.repositories.isEmpty {
                if model.isScanning { ProgressView() }
                else { EmptyLabel(String(localized: "No repositories found.\nAdd a folder in Settings (⌘,).")) }
            }
        }
    }

    private func row(_ tree: Worktree) -> some View {
        let status = model.statuses[tree.path]
        return SidebarRow(icon: tree.isMain ? "folder" : "square.on.square", title: tree.title,
                          isSelected: tree.path == model.worktreePath, isDisabled: tree.isMissing,
                          action: { model.select(worktree: tree.path) }) {
            if let status {
                AheadBehind(ahead: status.ahead, behind: status.behind)
                if status.isDirty {
                    DirtyDot()
                }
            }
        }
        .id(tree.path)
        .help(tree.isMissing ? String(localized: "Folder not found: \(tree.path)") : tree.path)
        .contextMenu {
            Button("Open in Finder") { model.revealInFinder(tree.path) }
            Button("Open in Terminal") { model.open(tree.path, with: model.terminalApp) }
            Button("Open in Editor") { model.open(tree.path, with: model.editorApp) }
        }
    }
}
