import SwiftUI
import TendrilCore

/// ② Changes / Stashes / Branches / リモート / Tags
struct SidebarList: View {
    @Environment(AppModel.self) private var model

    private var remotes: [(name: String, branches: [Branch])] {
        Dictionary(grouping: model.refs.remotes) { String($0.name.split(separator: "/").first ?? "") }
            .map { ($0.key, $0.value) }.sorted { $0.name < $1.name }
    }
    private var detachedHead: String? { model.status.branch == nil ? model.status.head : nil }

    private func isOpen(_ key: String) -> Bool { !model.collapsedSections.contains(key) }

    private func folderKey(_ section: String, _ name: String) -> String { model.folderKey(section, name) }

    private var localGroups: [BranchGroup] { BranchGroup.groups(model.refs.locals, first: model.refs.defaultBranch()) }
    private func remoteGroups(_ remote: (name: String, branches: [Branch])) -> [BranchGroup] {
        BranchGroup.groups(remote.branches, removing: remote.name + "/", first: model.refs.defaultBranch(ofRemote: remote.name))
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
        func section(_ key: String, _ children: () -> [Node]) -> [Node] {
            [.header(key, isOpen: isOpen(key))] + (isOpen(key) ? children() : [])
        }
        var result: [Node] = [.item(.changes)]
        if !model.stashes.isEmpty {
            // 見出しだが、フォルダと同じように、開いていても止まって ← で閉じられるようにする
            let isOpen = isOpen("stashes")
            result.append(.folder("stashes", isOpen: isOpen))
            if isOpen { result += model.stashes.map { .item(.stash($0.sha), parent: "stashes") } }
        }
        result += section("branches") {
            (detachedHead == nil ? [] : [.item(.ref("HEAD"), parent: "branches")])
                + nodes(localGroups, section: "branches")
        }
        for remote in remotes {
            let key = "remote:" + remote.name
            result += section(key) { nodes(remoteGroups(remote), section: key) }
        }
        if !model.refs.tags.isEmpty {
            let isOpen = isOpen("tags")
            result.append(.folder("tags", isOpen: isOpen))
            if isOpen { result += model.refs.tags.map { .item(.ref($0.refName), parent: "tags") } }
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            if let operation = model.status.operation { OperationBanner(operation: operation, model: model).paneBackground(1) }
            list
        }
    }

    private var list: some View {
        @Bindable var model = model
        return SidebarScroll(pane: 1, nodes: { nodes }, selection: { model.sidebarItem }, collapsed: $model.collapsedSections,
                      onSelect: { model.select(sidebar: $0) },
                      source: model.worktreePath,
                      onReturn: { model.activate($0) }) {
            if model.worktree != nil {
                row(.changes, icon: .changes, title: "Changes") {
                    let count = model.status.changedFileCount
                    if count > 0 { Text(verbatim: "\(count)")}
                }
                .contextMenu {
                    Button("Stash Changes…") { model.isNamingStash = true }.disabled(!model.canStash)
                }
                if !model.stashes.isEmpty {
                    SidebarHeader(key: "stashes", title: "Stashes", count: model.stashes.count, isExpanded: expansion($model.collapsedSections, "stashes")) {}
                        .padding(.top, 8)
                    if isOpen("stashes") {
                        ForEach(model.stashes) { stash in
                            row(.stash(stash.sha), icon: .stash, title: stash.message) {}
                                .help(Text(verbatim: "stash@{\(stash.index)}: \(stash.message)"))
                                .contextMenu {
                                    Button("Apply") { model.applyStash(stash) }
                                    Divider()
                                    DestructiveMenuButton("Drop…") { model.confirmDrop(stash) }
                                }
                        }
                    }
                }
                SidebarHeader(key: "branches", title: "Branches", count: model.refs.locals.count, isExpanded: expansion($model.collapsedSections, "branches")) {}
                    .dropTarget(model: model, accepts: \.canStartBranch, tip: { model.tipOnBranches($0) }) { model.dropOnBranches($0) }
                    .padding(.top, 8)
                if isOpen("branches") {
                    if let detachedHead {
                        row(.ref("HEAD"), icon: .commit, title: String(detachedHead.prefix(7)), isCurrent: true) {}
                            .help("A commit is checked out directly, not a branch (detached HEAD)")
                    }
                    groupRows(localGroups, section: "branches") { branchRow($0, indent: $1) }
                }
                ForEach(remotes, id: \.name) { remote in
                    let key = "remote:" + remote.name
                    SidebarHeader(key: key, title: "Remote: \(remote.name)", count: remote.branches.count,
                                  isExpanded: expansion($model.collapsedSections, key)) {}
                        .padding(.top, 8)
                    if isOpen(key) {
                        groupRows(remoteGroups(remote), section: key) { item, indent in
                            remoteRow(item, indent: indent)
                        }
                    }
                }
                if !model.refs.tags.isEmpty {
                    SidebarHeader(key: "tags", title: "Tags", count: model.refs.tags.count, isExpanded: expansion($model.collapsedSections, "tags")) {}
                        .padding(.top, 8)
                    if isOpen("tags") { ForEach(model.refs.tags) { tagRow($0) } }
                }
            }
        }
    }

    /// groupRows で並べる 1 行
    private enum GroupRow: Identifiable {
        case folder(name: String, items: [BranchGroup.Item])
        case branch(BranchGroup.Item, indent: Int)

        var id: String {
            switch self {
            case .folder(let name, _): "folder:" + name
            case .branch(let item, _): item.id
            }
        }
    }

    /// フォルダの行と、その中のブランチの行を並べる。
    /// ForEach を入れ子にすると、ブランチがフォルダに出入りしたとき、LazyVStack に古い行が残る。1 本の一覧にして防ぐ
    private func groupRows(_ groups: [BranchGroup], section: String,
                           @ViewBuilder row: @escaping (BranchGroup.Item, Int) -> some View) -> some View {
        let rows = groups.flatMap { group -> [GroupRow] in
            switch group {
            case .single(let item): return [.branch(item, indent: 0)]
            case .folder(let name, let items):
                let children = isOpen(folderKey(section, name)) ? items.map { GroupRow.branch($0, indent: 1) } : []
                return [.folder(name: name, items: items)] + children
            }
        }
        return ForEach(rows) { groupRow in
            switch groupRow {
            case .branch(let item, let indent): row(item, indent)
            case .folder(let name, let items):
                let key = folderKey(section, name)
                let isOpen = isOpen(key)
                // 閉じていても、現在のブランチが中にあるとわかるようにする
                let hidesCurrent = !isOpen && items.contains { $0.branch.isHead }
                SidebarRow(icon: isOpen ? .chevronDown : .chevronRight, title: name, isCurrent: hidesCurrent, groupKey: key,
                           action: { model.collapsedSections.formSymmetricDifference([key]) }) {
                    if !isOpen { Text(verbatim: "\(items.count)") }
                }
                .accessibilityValue(isOpen ? String(localized: "Expanded") : String(localized: "Collapsed"))
                .id("group:" + key)
            }
        }
    }

    private func row(_ item: SidebarItem, icon: Icon, title: String, indent: Int = 0, isCurrent: Bool = false,
                     @ViewBuilder trailing: () -> some View) -> some View {
        SidebarRow(icon: icon, title: title, isCurrent: isCurrent, isSelected: model.sidebarItem == item, indent: indent,
                   action: { model.select(sidebar: item) }, trailing: trailing)
            .id(item)
    }

    private func remoteRow(_ item: BranchGroup.Item, indent: Int) -> some View {
        let branch = item.branch
        return row(.ref(branch.refName), icon: .cloud, title: item.title, indent: indent) {
            if let pullRequest = model.pullRequest(of: branch) { PullRequestBadge(pullRequest: pullRequest) }
        }
            .activates { model.activate(.ref(branch.refName)) }
            .draggable(branch: branch, model: model)
            .dropTarget(model: model, accepts: { model.canRebase($0, onto: branch) },
                        tip: { model.tip(for: $0, onto: branch) }) { model.offerRebase($0, onto: branch) }
            .help(branch.name)
            .contextMenu {
                copyNameButton(branch)
                Divider()
                DestructiveMenuButton(model.isDefault(branch) ? "Delete (Default Branch)" : "Delete from Remote…",
                                      isDisabled: model.isDefault(branch) || model.remoteAction != nil) { model.confirmDeleteRemote(branch) }
            }
    }

    /// 見るだけ。作成・削除・push は用意しない
    private func tagRow(_ tag: Tag) -> some View {
        let date = tag.date.formatted(date: .numeric, time: .shortened)
        return row(.ref(tag.refName), icon: .tag, title: tag.name) {}
            .help([tag.name, tag.message, date].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n"))
    }

    private func copyNameButton(_ branch: Branch) -> some View {
        Button("Copy Branch Name") { NSPasteboard.copy(branch.name) }
    }

    /// マウスを重ねたときの説明。標準のツールチップは太字にできないので、名前だけの行にして目立たせる
    private func branchHelp(_ branch: Branch) -> String {
        var lines = [branch.name]
        if branch.isHead { lines.append(String(localized: "Current branch")) }
        if let upstream = branch.upstream {
            if branch.isUpstreamGone {
                lines.append("→ " + String(localized: "\(upstream) (deleted on remote)"))
            } else {
                lines.append("→ \(upstream)")
                lines.append(branch.ahead == 0 && branch.behind == 0 ? String(localized: "In sync with remote")
                    : String(localized: "\(branch.ahead) ahead, \(branch.behind) behind"))
            }
        } else {
            lines.append("→ None")
        }
        if let path = branch.worktreePath, !branch.isHead {
            lines.append("Worktree: " + (path as NSString).abbreviatingWithTildeInPath)
        }
        return lines.joined(separator: "\n")
    }

    private func branchRow(_ item: BranchGroup.Item, indent: Int) -> some View {
        let branch = item.branch
        let isElsewhere = branch.worktreePath != nil && !branch.isHead
        // 左の記号は、どこで使っているか。①の行の記号とそろえる
        let icon: Icon = !isElsewhere ? .branch : branch.worktreePath == model.repository?.path ? .folder : .worktree
        return row(.ref(branch.refName), icon: icon, title: item.title, indent: indent, isCurrent: branch.isHead) {
            AheadBehind(ahead: branch.ahead, behind: branch.behind)
            if let pullRequest = model.pullRequest(of: branch) { PullRequestBadge(pullRequest: pullRequest) }
        }
        .accessibilityValue(branch.isHead ? String(localized: "Current branch") : isElsewhere ? String(localized: "Checked out in another Worktree") : "")
        .activates { model.activate(.ref(branch.refName)) }
        .draggable(branch: branch, model: model)
        .dropTarget(model: model, accepts: { model.canRebase($0, onto: branch) || model.canCherryPick($0, onto: branch) },
                    tip: { model.tip(for: $0, onto: branch) }) {
            if case .commits(let commits) = $0 { model.cherryPick(commits) } else { model.offerRebase($0, onto: branch) }
        }
        .help(branchHelp(branch))
        .contextMenu {
            if isElsewhere { Button("Go to This Worktree") { model.goToWorktree(of: branch) } }
            UpstreamMenu(branch: branch, model: model)
            Button("Rename…") { model.askNewName(of: branch) }
            copyNameButton(branch)
            Divider()
            // 削除できないときは、理由を見せて押せなくする
            DestructiveMenuButton(branch.isHead ? "Delete (Current Branch)" : isElsewhere ? "Delete (Used by a Worktree)" : "Delete",
                                  isDisabled: branch.isHead || isElsewhere) { model.deleteBranch(branch) }
        }
    }
}

/// 追いかけるリモートのブランチを選ぶ。今のものにチェックを付ける
private struct UpstreamMenu: View {
    let branch: Branch
    let model: AppModel

    var body: some View {
        // よく選ぶ、同じ名前のものを上に置く
        let same = model.refs.remotes.filter { RefSnapshot.localName(ofRemote: $0.name) == branch.name }
        let others = model.refs.remotes.filter { RefSnapshot.localName(ofRemote: $0.name) != branch.name }
        Menu("Upstream") {
            item("None", isOn: branch.upstream == nil) { model.setUpstream(of: branch, to: nil) }
            Divider()
            // リモートから消えたものなど、下の一覧に無いもの
            if let upstream = branch.upstream, !model.refs.remotes.contains(where: { $0.name == upstream }) {
                item(branch.isUpstreamGone ? String(localized: "\(upstream) (deleted on remote)") : upstream, isOn: true) {}.disabled(true)
            }
            choices(same)
            choices(others)
        }
    }

    private func choices(_ remotes: [Branch]) -> some View {
        ForEach(remotes) { remote in
            item(remote.name, isOn: branch.upstream == remote.name) { model.setUpstream(of: branch, to: remote) }
        }
    }

    private func item(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Toggle(isOn: Binding(get: { isOn }, set: { _ in action() })) { Text(verbatim: title) }
    }
}

private extension View {
    /// 1 回目のクリックでは、いつもどおり選択する
    func activates(_ action: @escaping () -> Void) -> some View {
        simultaneousGesture(TapGesture(count: 2).onEnded(action))
    }
}

/// Rebase などが途中で止まっている間、一覧の上に出す。どのコミットを見ていても、続けるか抜け出せるようにする
private struct OperationBanner: View {
    let operation: OperationState
    let model: AppModel

    var body: some View {
        let conflicts = model.status.conflictCount, isMerge = operation.kind == .merge
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold)
                Text(summary(conflicts))
                Group {
                    if conflicts > 0 { Text("Fix the files, then select their checkboxes.") }
                    else if isMerge { Text("Commit in Changes to finish the merge.") }
                    else { Text("Check the changes, then click Continue.") }
                }
                .font(.subheadline).foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            if !isMerge, operation.total > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    if operation.total > 1 {
                        ProgressView(value: Double(min(operation.step, operation.total)), total: Double(operation.total)).accessibilityLabel(Text(verbatim: title))
                    }
                    Text(progress).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).help(progress)
                }
            }
            HStack(spacing: 6) {
                if !isMerge {
                    button("Continue") { model.continueOperation() }
                        .buttonStyle(.borderedProminent).disabled(!model.canContinue)
                        .help(conflicts > 0 ? "Mark all conflicted files as resolved first" : "Commit the staged changes and go on")
                    button("Skip") { model.confirmSkip() }.help("Leave this commit out and go on")
                }
                button("Abort") { model.abortOperation() }.help("Go back to before the \(operation.kind.name)")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.yellow.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        .padding([.horizontal, .top], 8)
        .accessibilityElement(children: .contain)
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(verbatim: title).lineLimit(1).fixedSize().frame(maxWidth: .infinity) }
    }

    private var title: String {
        switch (operation.kind, operation.branch, operation.onto) {
        case (.rebase, let branch?, let onto?): String(localized: "Rebasing “\(branch)” onto “\(onto)”")
        case (.rebase, nil, let onto?): String(localized: "Rebasing onto “\(onto)”")
        case (.rebase, _, _): String(localized: "Rebasing")
        case (.fixup, let branch?, _): String(localized: "Integrating fixups on “\(branch)”")
        case (.fixup, _, _): String(localized: "Integrating fixups")
        case (.merge, let branch?, let other?): String(localized: "Merging “\(other)” into “\(branch)”")
        case (.merge, _, _): String(localized: "Merging")
        case (.cherryPick, let branch?, _): String(localized: "Cherry-picking to “\(branch)”")
        case (.cherryPick, _, _): String(localized: "Cherry-picking")
        case (.revert, let branch?, _): String(localized: "Reverting on “\(branch)”")
        case (.revert, _, _): String(localized: "Reverting")
        }
    }

    private func summary(_ conflicts: Int) -> String {
        switch (conflicts, operation.resolved) {
        case (0, 0): String(localized: "No unresolved conflicts")
        case (0, let resolved): String(localized: "No unresolved conflicts (\(resolved) resolved)")
        case (_, 0): String(localized: "Unresolved conflicts: \(conflicts)")
        case (_, let resolved): String(localized: "Unresolved conflicts: \(conflicts) (\(resolved) resolved)")
        }
    }

    private var progress: String {
        guard operation.total > 1 else { return operation.subject.map { String(localized: "Applying “\($0)”") } ?? "" }
        return operation.subject.map { String(localized: "\(operation.step) of \(operation.total): Applying “\($0)”") }
            ?? String(localized: "\(operation.step) of \(operation.total)")
    }
}
