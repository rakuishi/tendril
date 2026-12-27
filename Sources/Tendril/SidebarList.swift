import SwiftUI
import TendrilCore

/// ② Working Copy / Branches / リモート / Stashes
struct SidebarList: View {
    @Environment(AppModel.self) private var model

    private var remotes: [(name: String, branches: [Branch])] {
        Dictionary(grouping: model.refs.remotes) { String($0.name.split(separator: "/").first ?? "") }
            .map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }
    private var detachedHead: String? { model.status.branch == nil ? model.status.head : nil }

    private func isOpen(_ key: String) -> Bool { !model.collapsedSections.contains(key) }

    /// 開閉はリポジトリごとに覚える
    private func folderKey(_ section: String, _ name: String) -> String {
        "folder:\(model.repository?.path ?? ""):\(section)/\(name)"
    }

    private func remoteGroups(_ remote: (name: String, branches: [Branch])) -> [BranchGroup] {
        BranchGroup.groups(remote.branches, removing: remote.name + "/")
    }

    private typealias Node = OutlineNavigator<SidebarItem>.Node

    private func nodes(_ groups: [BranchGroup], section: String) -> [Node] {
        groups.flatMap { group -> [Node] in
            switch group {
            case .single(let item): return [.item(.ref(item.branch.refName), parent: section)]
            case .folder(let name, let items):
                let key = folderKey(section, name)
                let children = isOpen(key) ? items.map { Node.item(.ref($0.branch.refName), parent: key) } : []
                return [.folder(key, isOpen: isOpen(key), parent: section)] + children
            }
        }
    }

    /// 矢印キーで動くための、表示中の行の並び。body の並びと合わせる
    private var nodes: [Node] {
        guard model.worktree != nil else { return [] }
        func section(_ key: String, closesOnLeft: Bool = false, _ children: () -> [Node]) -> [Node] {
            [.header(key, isOpen: isOpen(key), closesOnLeft: closesOnLeft)] + (isOpen(key) ? children() : [])
        }
        var result: [Node] = [.item(.workingCopy)]
        if !model.stashes.isEmpty {
            result += section("stashes", closesOnLeft: true) { model.stashes.map { .item(.stash($0.sha), parent: "stashes") } }
        }
        result += section("branches") {
            (detachedHead == nil ? [] : [.item(.ref("HEAD"), parent: "branches")])
                + nodes(BranchGroup.groups(model.refs.locals), section: "branches")
        }
        for remote in remotes {
            let key = "remote:" + remote.name
            result += section(key) { nodes(remoteGroups(remote), section: key) }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            if let rebase = model.status.rebase { RebaseBanner(rebase: rebase, conflicts: model.status.conflictCount) { model.abortRebase() } }
            list
        }
    }

    private var list: some View {
        @Bindable var model = model
        return SidebarScroll(pane: 1, nodes: { nodes }, selection: { model.sidebarItem }, collapsed: $model.collapsedSections,
                      onSelect: { model.select(sidebar: $0) },
                      onReturn: { if case .ref(let ref) = $0 { model.jumpToWorktree(of: ref) } }) {
            if model.worktree != nil {
                row(.workingCopy, icon: "git.changes", title: "Working Copy") {
                    let count = model.status.changedFileCount
                    if count > 0 { Text(verbatim: "\(count)") }
                }
                .contextMenu {
                    Button("Stash Changes…") { model.isNamingStash = true }.disabled(!model.canStash)
                }
                if !model.stashes.isEmpty {
                    SidebarHeader(key: "stashes", title: "Stashes", count: model.stashes.count, isExpanded: expansion($model.collapsedSections, "stashes")) {}
                        .padding(.top, 8)
                    if isOpen("stashes") {
                        ForEach(model.stashes) { stash in
                            row(.stash(stash.sha), icon: "tray", title: stash.message) {}
                                .help(Text(verbatim: "stash@{\(stash.index)}: \(stash.message)"))
                                .contextMenu {
                                    Button("Apply") { model.applyStash(stash) }
                                    Button("Drop…") { model.confirmDrop(stash) }
                                }
                        }
                    }
                }
                SidebarHeader(key: "branches", title: "Branches", count: model.refs.locals.count, isExpanded: expansion($model.collapsedSections, "branches")) {}
                    .padding(.top, 8)
                if isOpen("branches") {
                    if let detachedHead {
                        row(.ref("HEAD"), icon: "git.commit", title: String(detachedHead.prefix(7))) { HeadChip() }
                            .help("A commit is checked out directly, not a branch (detached HEAD)")
                    }
                    groupRows(BranchGroup.groups(model.refs.locals), section: "branches") { branchRow($0, indent: $1) }
                }
                ForEach(remotes, id: \.name) { remote in
                    let key = "remote:" + remote.name
                    SidebarHeader(key: key, title: "Remote: \(remote.name)", count: remote.branches.count,
                                  isExpanded: expansion($model.collapsedSections, key)) {}
                        .padding(.top, 8)
                    if isOpen(key) {
                        groupRows(remoteGroups(remote), section: key) { item, indent in
                            row(.ref(item.branch.refName), icon: "cloud", title: item.title, indent: indent) {}
                                .help(item.branch.name)
                        }
                    }
                }
            }
        }
    }

    /// フォルダの行と、その中のブランチの行を並べる
    private func groupRows(_ groups: [BranchGroup], section: String,
                           @ViewBuilder row: @escaping (BranchGroup.Item, Int) -> some View) -> some View {
        ForEach(groups) { group in
            switch group {
            case .single(let item): row(item, 0)
            case .folder(let name, let items):
                let key = folderKey(section, name)
                let isOpen = isOpen(key)
                // 閉じていても、現在のブランチが中にあるとわかるようにする
                let hidesCurrent = !isOpen && items.contains { $0.branch.isHead }
                SidebarRow(icon: isOpen ? "chevron.down" : "chevron.right", title: name, groupKey: key,
                           action: { model.collapsedSections.formSymmetricDifference([key]) }) {
                    if !isOpen { Text(verbatim: "\(items.count)") }
                    if hidesCurrent { HeadChip() }
                }
                .accessibilityValue(isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .id("group:" + key)
                if isOpen { ForEach(items) { row($0, 1) } }
            }
        }
    }

    private func row(_ item: SidebarItem, icon: String, title: String, indent: Int = 0,
                     @ViewBuilder trailing: () -> some View) -> some View {
        SidebarRow(icon: icon, title: title, isSelected: model.sidebarItem == item, indent: indent,
                   action: { model.select(sidebar: item) }, trailing: trailing)
            .id(item)
    }

    private func branchRow(_ item: BranchGroup.Item, indent: Int) -> some View {
        let branch = item.branch
        let isElsewhere = branch.worktreePath != nil && !branch.isHead
        var help = [branch.name]
        if let upstream = branch.upstream { help.append(branch.isUpstreamGone ? String(localized: "\(upstream) (deleted on remote)") : "→ \(upstream)") }
        if isElsewhere, let path = branch.worktreePath { help.append(String(localized: "Double-click or press Return to go to \(path)")) }
        return row(.ref(branch.refName), icon: "git.branch", title: item.title, indent: indent) {
            AheadBehind(ahead: branch.ahead, behind: branch.behind)
            if branch.isHead { HeadChip() }
            if isElsewhere { Image(systemName: "square.on.square").accessibilityLabel("Checked out in another Worktree") }
        }
        .simultaneousGesture(TapGesture(count: 2).onEnded { model.jumpToWorktree(of: branch.refName) })
        .help(help.joined(separator: "\n"))
        .contextMenu {
            if isElsewhere { Button("Go to This Worktree") { model.jumpToWorktree(of: branch.refName) } }
            Button("Copy Branch Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(branch.name, forType: .string)
            }
        }
    }
}

/// Rebase が途中で止まっている間、一覧の上に出す。どのコミットを見ていても、抜け出せるようにする
private struct RebaseBanner: View {
    let rebase: RebaseState
    let conflicts: Int
    let onAbort: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Group {
                        if conflicts > 0 { Text("\(conflicts) conflicted files") }
                        else { Text("No conflicts left. To continue, run “git rebase --continue” in Terminal.") }
                    }
                    .font(.subheadline).foregroundStyle(.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: onAbort) { Text(verbatim: "Abort").frame(maxWidth: .infinity) }
                .help("Go back to before the rebase")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding([.horizontal, .top], 8)
        .accessibilityElement(children: .contain)
    }

    private var title: String {
        let name = rebase.branch.map { String(localized: "Rebasing \($0)") } ?? String(localized: "Rebasing")
        return rebase.total > 0 ? "\(name) (\(rebase.step)/\(rebase.total))" : name
    }
}
