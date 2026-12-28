import AppKit
import TendrilCore

/// ドラッグ中のブランチかコミット
enum DragItem {
    case branch(Branch)
    /// 履歴に出ている順。必ず 1 つ以上ある
    case commits([Commit])

    /// ほかのアプリや入力欄に落としたときに入る文字
    var text: String {
        switch self {
        case .branch(let branch): branch.name
        case .commits(let commits): commits.map(\.sha).joined(separator: "\n")
        }
    }
    var start: BranchStart {
        switch self {
        case .branch(let branch): branch.isRemote ? .remote(branch.refName) : .local(branch.refName)
        case .commits(let commits): .commit(commits[0].sha)
        }
    }
    /// 始点は 1 つなので、複数のコミットからはブランチを作れない
    var canStartBranch: Bool { if case .commits(let commits) = self { commits.count == 1 } else { true } }
}

/// ブランチの名前を入れるシートの内容
struct NewBranchRequest: Identifiable {
    let id = UUID()
    let source: DragItem
    /// シートを出したときの作業場所
    let path: String
    /// 最初に入れておく名前。元のブランチの名前にする
    let suggestedName: String
    /// ブランチと一緒に Worktree も作る
    var makesWorktree = false
    /// 新しく作らずに、このブランチの名前を変える
    var renamed: Branch?
}

extension Branch {
    var isRemote: Bool { refName.hasPrefix("refs/remotes/") }
}

// MARK: ブランチ

extension AppModel {
    /// ブランチの行のダブルクリックと Return。使える状態にする：切り替える、手元に持ってくる、使っている場所へ移る
    func activate(_ item: SidebarItem) {
        guard case .ref(let ref) = item, let branch = (refs.locals + refs.remotes).first(where: { $0.refName == ref }) else { return }
        if branch.isRemote {
            switch refs.checkout(ofRemote: branch) {
            case .create(let name): createBranch(name, from: .remote(branch.refName), switching: true)
            case .existing(let local):
                if local.isHead || local.worktreePath == nil { select(sidebar: .ref(local.refName)) }
                activate(.ref(local.refName))
            case .unrelated(let name):
                failure = Failure(
                    title: String(localized: "Couldn’t check out “\(branch.name)”"),
                    message: String(localized: "The upstream of your branch “\(name)” isn’t “\(branch.name)”.\nTo use another name, drag “\(branch.name)” onto “Branches”."))
            }
        } else if branch.isHead {
            return
        } else if branch.worktreePath != nil {
            goToWorktree(of: branch)
        } else {
            switchBranch(to: branch.name)
        }
    }

    func goToWorktree(of branch: Branch) {
        guard let path = branch.worktreePath else { return }
        if repositories.flatMap(\.worktrees).first(where: { $0.path == path })?.isMissing == true {
            failure = Failure(
                title: String(localized: "Couldn’t go to the Worktree"),
                message: String(localized: "Its folder is gone:\n\((path as NSString).abbreviatingWithTildeInPath)") + "\n\n"
                    + String(localized: "To use this branch again, right-click the Worktree in the list and choose “Remove from List…”."))
        } else {
            select(worktree: path)
        }
    }

    private func switchBranch(to name: String) {
        enqueue(String(localized: "Couldn’t switch to “\(name)”")) { [self] client, path in
            record(try await client.switchBranch(to: name, in: path), at: path)
            endAmending(at: path)
            show(toast: String(localized: "Switched to “\(name)”"))
        }
    }

    func createBranch(_ name: String, from start: BranchStart, switching: Bool) {
        enqueue(String(localized: "Couldn’t create “\(name)”")) { [self] client, path in
            record(try await client.createBranch(name, from: start, switching: switching, in: path), at: path)
            if switching { endAmending(at: path) }
            if worktreePath == path { reveal(branch: name) }
            show(toast: switching ? String(localized: "Created and switched to “\(name)”") : String(localized: "Created “\(name)”"))
        }
    }

    /// 失われるコミットがあるときだけ確認する
    func deleteBranch(_ branch: Branch) {
        guard let path = operablePath else { return }
        Task {
            guard await !client.isMerged(branch, in: path) else { return deleteBranchNow(branch, at: path) }
            guard worktreePath == path else { return }
            confirmation = Confirmation(
                title: String(localized: "Delete “\(branch.name)”?"),
                message: String(localized: "It has commits that haven’t been merged or pushed.") + "\n\n"
                    + String(localized: "You can undo this with ⌘Z until you quit the app."),
                button: String(localized: "Delete Branch")) { [self] in deleteBranchNow(branch, at: path) }
        }
    }

    private func deleteBranchNow(_ branch: Branch, at path: String) {
        guard worktreePath == path else { return }
        enqueue(String(localized: "Couldn’t delete “\(branch.name)”")) { [self] client, path in
            record(try await client.deleteBranch(branch, in: path), at: path)
            show(toast: String(localized: "Deleted “\(branch.name)”"))
        }
    }

    func askNewName(of branch: Branch) {
        guard let path = operablePath else { return }
        newBranch = NewBranchRequest(source: .branch(branch), path: path, suggestedName: branch.name, renamed: branch)
    }

    private func renameBranch(_ branch: Branch, to name: String) {
        enqueue(String(localized: "Couldn’t rename “\(branch.name)”")) { [self] client, path in
            try await followingRename(from: branch.name, to: name, at: path) {
                record(try await client.renameBranch(branch, to: name, in: path), at: path)
            }
            show(toast: String(localized: "Renamed to “\(name)”"))
        }
    }

    /// 名前が変わっても、②で選んだままにする。使っている Worktree は①の表示も変わる
    func followingRename(from old: String, to new: String, at path: String, _ body: () async throws -> Void) async throws {
        // 変えた直後に画面が読み直されることがあるので、先に伝えておく
        if worktreePath == path, sidebarItem == .ref("refs/heads/" + old) { reveal(branch: new) }
        do { try await body() } catch {
            if branchToReveal == new { branchToReveal = nil }
            throw error
        }
        await reloadRepository(at: path)
    }

    /// 追いかけるリモートのブランチを変える。nil なら外す
    func setUpstream(of branch: Branch, to upstream: Branch?) {
        guard branch.upstream != upstream?.name else { return }
        enqueue(String(localized: "Couldn’t change the upstream of “\(branch.name)”")) { [self] client, path in
            record(try await client.setUpstream(of: branch, to: upstream?.refName, in: path), at: path)
            show(toast: upstream.map { String(localized: "“\(branch.name)” now tracks “\($0.name)”") }
                ?? String(localized: "“\(branch.name)” no longer tracks a remote branch"))
        }
    }

    // MARK: ドラッグ＆ドロップ

    /// 「Branches」見出しに落としたとき
    func dropOnBranches(_ item: DragItem) { askBranchName(for: item, makesWorktree: false) }

    func canDrop(on repo: Repository) -> Bool { repo.path == repository?.path }

    /// ①の行に落としたとき。どのブランチで作るかが決まらないときだけ、名前を聞く
    func dropOnWorkspace(_ item: DragItem) {
        switch worktreePlan(for: item) {
        case .new(let name, let start): createWorktree(newBranch: name, from: start)
        case .existing(let name): createWorktree(branch: name)
        case .ask: askBranchName(for: item, makesWorktree: true)
        }
    }

    private enum WorktreePlan { case new(String, from: BranchStart), existing(String), ask }

    private func worktreePlan(for item: DragItem) -> WorktreePlan {
        guard case .branch(let branch) = item else { return .ask }
        guard branch.isRemote else { return branch.worktreePath == nil ? .existing(branch.name) : .ask }
        switch refs.checkout(ofRemote: branch) {
        case .create(let name): return .new(name, from: .remote(branch.refName))
        case .existing(let local) where local.worktreePath == nil: return .existing(local.name)
        default: return .ask
        }
    }

    // MARK: ドラッグ中の説明

    func tipOnWorkspace(_ item: DragItem) -> String {
        switch worktreePlan(for: item) {
        case .new(let name, _), .existing(let name): String(localized: "Create a Worktree for “\(name)”")
        case .ask: String(localized: "Create a Worktree with a new branch")
        }
    }

    func tipOnBranches(_ item: DragItem) -> String {
        if case .branch(let branch) = item { String(localized: "Create a branch from “\(branch.name)”") }
        else { String(localized: "Create a branch from this commit") }
    }

    /// できないとわかっているときは、理由を出す
    func tip(for item: DragItem, onto target: Branch) -> String {
        switch item {
        case .branch(let branch): rebaseProblem(branch) ?? String(localized: "Rebase “\(branch.name)” onto “\(target.name)”")
        case .commits(let commits): cherryPickProblem(commits) ?? (commits.count == 1 ? String(localized: "Cherry-pick to “\(target.name)”")
            : String(localized: "Cherry-pick \(commits.count) commits to “\(target.name)”"))
        }
    }

    private func askBranchName(for item: DragItem, makesWorktree: Bool) {
        guard let path = operablePath else { return }
        var name = ""
        if case .branch(let branch) = item { name = branch.isRemote ? RefSnapshot.localName(ofRemote: branch.name) : branch.name }
        newBranch = NewBranchRequest(source: item, path: path, suggestedName: name, makesWorktree: makesWorktree)
    }

    /// 作るだけで、切り替えない。作ったブランチを②で選ぶので、続けてダブルクリックで切り替えられる
    func submit(_ request: NewBranchRequest, name: String) {
        newBranch = nil
        guard worktreePath == request.path else { return }
        if let branch = request.renamed { return renameBranch(branch, to: name) }
        if request.makesWorktree { createWorktree(newBranch: name, from: request.source.start) }
        else { createBranch(name, from: request.source.start, switching: false) }
    }

    // MARK: Worktree

    func newWorktreePath(for branch: String) -> String? {
        repository.map { GitClient.worktreePath(for: branch, of: $0, base: worktreeFolder) }
    }

    private func createWorktree(branch: String) {
        createWorktree(named: branch) { try await $0.createWorktree(at: $1, branch: branch, in: $2) }
    }

    private func createWorktree(newBranch name: String, from start: BranchStart) {
        createWorktree(named: name) { try await $0.createWorktree(at: $1, newBranch: name, from: start, in: $2) }
    }

    /// 作ったあとも今の場所に残る。すぐに ⌘Z で戻せるようにするため
    private func createWorktree(named name: String, _ work: @escaping (GitClient, String, String) async throws -> UndoEntry) {
        show(toast: String(localized: "Creating a Worktree…"), .progress)
        enqueue(String(localized: "Couldn’t create the Worktree")) { [self] client, path in
            guard let target = newWorktreePath(for: name), worktreePath == path else { return }
            record(try await work(client, target, path), at: path)
            await reloadRepository(at: path)
            show(toast: String(localized: "Created a Worktree for “\(name)”"))
        }
    }

    /// 削除の処理を動かし、取り消しを記録する場所。選んでいる場所が使えれば、そこにする
    private func host(for tree: Worktree, in repo: Repository) -> String? {
        let others = repo.worktrees.filter { $0.path != tree.path && !$0.isMissing }
        return (others.first { $0.path == worktreePath } ?? others.first)?.path
    }

    func canDelete(_ tree: Worktree, in repo: Repository) -> Bool { !tree.isMain && host(for: tree, in: repo) != nil }

    func confirmDelete(_ tree: Worktree, in repo: Repository) {
        guard canDelete(tree, in: repo), let host = host(for: tree, in: repo) else { return }
        let name = (tree.path as NSString).abbreviatingWithTildeInPath
        guard !tree.isMissing else {
            confirmation = Confirmation(
                title: String(localized: "Remove the Worktree “\(tree.title)” from the list?"),
                message: String(localized: "Its folder is gone:\n\(name)") + "\n\n" + String(localized: "The branch and its commits stay. You can’t undo this."),
                button: String(localized: "Remove from List")) { [self] in forget(tree, host: host) }
            return
        }
        Task {
            let check: WorktreeRemovalCheck
            do { check = try await client.checkRemoval(of: tree, in: host) } catch {
                return reportFailure(String(localized: "Couldn’t check the Worktree"), error)
            }
            var lines: [String] = []
            if check.changes > 0 { lines.append(String(localized: "\(check.changes) files have uncommitted changes. You can’t get them back.")) }
            if check.isInterrupted { lines.append(String(localized: "A merge or rebase in progress will be lost.")) }
            if check.hasLooseCommits { lines.append(String(localized: "It has commits that aren’t on any branch.")) }
            let message = [String(localized: "Deletes this folder, including files that git ignores:\n\(name)"), lines.joined(separator: "\n"),
                           String(localized: "⌘Z brings back the Worktree, but not uncommitted changes or ignored files.")]
            var alternative: (button: String, action: @MainActor () -> Void)?
            if let branch = check.mergedBranch {
                alternative = (String(localized: "Delete Worktree and Branch"), { [self] in delete(tree, branch: branch, force: check.losesWork, host: host) })
            }
            confirmation = Confirmation(
                title: String(localized: "Delete the Worktree “\(tree.title)”?"), message: message.filter { !$0.isEmpty }.joined(separator: "\n\n"),
                button: String(localized: "Delete Worktree"), alternative: alternative, isAlternativeDestructive: true
            ) { [self] in delete(tree, branch: nil, force: check.losesWork, host: host) }
        }
    }

    private func delete(_ tree: Worktree, branch: Branch?, force: Bool, host: String) {
        let previous = worktreePath
        // 消す場所を開いたままにしない。別のリポジトリを見ていたときも、⌘Z がこの削除に効くように移る
        select(worktree: host, immediately: true)
        guard worktreePath == host else { return }
        show(toast: String(localized: "Deleting the Worktree…"), .progress)
        enqueue(String(localized: "Couldn’t delete the Worktree")) { [self] client, path in
            let entry: UndoEntry?
            do { entry = try await client.deleteWorktree(tree, force: force, branch: branch, in: path) } catch {
                await reloadRepository(at: path)
                if let previous, worktreePath == host { select(worktree: previous) }
                throw error
            }
            record(entry, at: path)
            undoHistories[tree.path] = nil
            amendMessages[tree.path] = nil
            await reloadRepository(at: path)
            if branch != nil, entry?.deletesBranch == false { show(toast: String(localized: "Deleted the Worktree, but not the branch"), .warning) }
            else { show(toast: String(localized: "Deleted “\(tree.title)”")) }
        }
    }

    private func forget(_ tree: Worktree, host: String) {
        select(worktree: host, immediately: true)
        guard worktreePath == host else { return }
        enqueue(String(localized: "Couldn’t remove the Worktree from the list")) { [self] client, path in
            try await client.forgetWorktree(tree, in: path)
            await reloadRepository(at: path)
        }
    }
}
