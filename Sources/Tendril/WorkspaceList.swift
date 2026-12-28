import SwiftUI
import TendrilCore

/// ① 作業場所の一覧。メインはリポジトリ名とブランチ名の 2 行、Worktree はその下に字下げして、ブランチ名だけの 1 行で並べる
struct WorkspaceList: View {
    @Environment(AppModel.self) private var model

    private var nodes: [OutlineNavigator<String>.Node] {
        model.visibleRepositories.flatMap(\.worktrees).filter { !$0.isMissing }.map { .item($0.path) }
    }

    var body: some View {
        SidebarScroll(pane: 0, nodes: { nodes }, selection: { model.selectedWorktreePath }, collapsed: .constant([]),
                      onSelect: { model.select(worktree: $0) }) {
            ForEach(model.visibleRepositories) { repo in
                ForEach(repo.worktrees) { row($0, in: repo) }
            }
        }
        .overlay {
            if model.repositories.isEmpty {
                if model.isScanning { ProgressView() }
                else { EmptyLabel(String(localized: "No repositories found.\nChoose a folder in Settings (⌘,).")) }
            }
        }
    }

    private func row(_ tree: Worktree, in repo: Repository) -> some View {
        let status = model.statuses[tree.path]
        let isPinned = model.pinned.contains(repo.path)
        // bare リポジトリにはメインの行が無いので、Worktree もリポジトリ名を出して 2 行にする
        let isChild = !tree.isMain && repo.worktrees.contains(where: \.isMain)
        // 上に固定したものは、アイコンを塗りつぶして示す
        let showsPin = isPinned && !isChild
        let icon: Icon = tree.isMain ? (showsPin ? .folderFill : .folder) : (showsPin ? .worktreeFill : .worktree)
        return SidebarRow(icon: icon, iconColor: showsPin ? .accentColor : .secondary, title: isChild ? tree.title : repo.name,
                          detail: isChild ? nil : tree.title,
                          isSelected: tree.path == model.selectedWorktreePath, isDisabled: tree.isMissing, indent: isChild ? 1 : 0,
                          action: { model.select(worktree: tree.path) }) {
            if let status {
                AheadBehind(ahead: status.ahead, behind: status.behind)
                if status.isDirty {
                    DirtyDot()
                }
            }
        }
        .id(tree.path)
        .accessibilityValue(showsPin ? Text("Kept at top") : Text(verbatim: ""))
        .accessibilityHint(isChild ? Text(verbatim: "Worktree: \(repo.name)") : Text(verbatim: ""))
        .dropTarget(model: model, isEnabled: model.canDrop(on: repo), accepts: \.canStartBranch, tip: { model.tipOnWorkspace($0) }) { model.dropOnWorkspace($0) }
        .help(tree.isMissing ? String(localized: "Folder not found: \(tree.path)") : "\(repo.name) / \(tree.title)\n\(tree.path)")
        .contextMenu {
            OpenMenu(path: tree.path, webURL: repo.webURL, model: model)
            Button(isPinned ? "Remove from Top" : "Keep at Top") { model.togglePin(repo) }
            if model.canDelete(tree, in: repo) {
                Divider()
                DestructiveMenuButton(tree.isMissing ? "Remove from List…" : "Delete Worktree…") { model.confirmDelete(tree, in: repo) }
            }
        }
    }
}
