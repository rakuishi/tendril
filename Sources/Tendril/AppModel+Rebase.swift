import Foundation
import TendrilCore

// MARK: Rebase と、途中で止まった操作

extension AppModel {
    // MARK: 始める

    /// 手元のブランチだけを、ほかのブランチの上に載せ直せる
    func canRebase(_ item: DragItem, onto target: Branch) -> Bool {
        guard case .branch(let branch) = item, status.operation == nil else { return false }
        return !branch.isRemote && branch.refName != target.refName
    }

    /// 始める前にわかる、Rebase できない理由
    func rebaseProblem(_ branch: Branch) -> String? {
        branch.worktreePath != nil && !branch.isHead ? String(localized: "This branch is checked out in another Worktree. Rebase it from there.") : nil
    }

    /// 落とす場所を間違えても始まらないよう、確認する
    func offerRebase(_ item: DragItem, onto target: Branch) {
        guard case .branch(let branch) = item, let path = worktreePath else { return }
        if let problem = rebaseProblem(branch) {
            failure = Failure(title: String(localized: "Couldn’t rebase “\(branch.name)”"), message: problem)
            return
        }
        let undo = String(localized: "You can undo this with ⌘Z.")
        confirmation = Confirmation(
            title: String(localized: "Rebase “\(branch.name)” onto “\(target.name)”?"),
            message: branch.isHead ? undo : String(localized: "Switches to “\(branch.name)” first.") + "\n" + undo,
            button: "Rebase", isDestructive: false
        ) { [self] in if worktreePath == path { rebase(branch, onto: target) } }
    }

    /// 今のブランチでなければ、先に切り替える。切り替えは別に記録するので、⌘Z で 1 つずつ戻せる
    func rebase(_ branch: Branch, onto target: Branch) {
        enqueue(String(localized: "Couldn’t rebase “\(branch.name)”")) { [self] client, path in
            if !branch.isHead {
                record(try await client.switchBranch(to: branch.name, in: path), at: path)
                endAmending(at: path)
            }
            finish(OperationOutcome(result: try await client.rebase(onto: target.refName, in: path)), .rebase, at: path)
        }
    }

    private func finish(_ outcome: OperationOutcome, _ kind: OperationState.Kind, at path: String) {
        var note = ""
        if outcome.skipped > 0 { note = String(localized: " (skipped \(outcome.skipped) with nothing to change)") }
        switch outcome.result {
        case .upToDate:
            let text = switch kind {
            case .cherryPick where outcome.skipped > 0: String(localized: "This branch already has those changes")
            case .revert where outcome.skipped > 0: String(localized: "Those changes are no longer on this branch")
            case .cherryPick, .revert: String(localized: "Finished the \(kind.name)")
            default: String(localized: "Already up to date")
            }
            show(toast: text, .note)
        case .finished(let entry):
            record(entry, at: path)
            endAmending(at: path)
            show(toast: String(localized: "Finished the \(kind.name)") + note)
        case .changesConflicted(let entry):
            record(entry, at: path)
            endAmending(at: path)
            reportConflictedChanges(String(localized: "The \(kind.name) finished. Fix the conflicted files.\nYour original changes are also in the stash “autostash”."), at: path)
        case .stopped:
            endAmending(at: path)
            reportStopped(kind, note: note, at: path)
        }
    }

    /// 次にすることは、②の上のバナーに出る
    func reportStopped(_ kind: OperationState.Kind, note: String = "", at path: String) {
        showConflicts(at: path)
        show(toast: String(localized: "The \(kind.name) stopped because of conflicts") + note, .warning)
    }

    /// 退避した未コミットの変更が、戻すときに競合した
    func reportConflictedChanges(_ message: String, at path: String) {
        showConflicts(at: path)
        failure = Failure(title: String(localized: "Your uncommitted changes conflict"), message: message)
    }

    private func showConflicts(at path: String) {
        if worktreePath == path { select(sidebar: .changes) }
    }

    // MARK: 続ける

    /// Merge は、続けるのではなくコミットして終わらせる
    var canContinue: Bool { status.operation.map { $0.kind != .merge } ?? false && status.conflictCount == 0 }

    func continueOperation() {
        guard canContinue, let state = status.operation else { return }
        enqueue(String(localized: "Couldn’t continue the \(state.kind.name)")) { [self] client, path in
            finish(try await client.continueOperation(state, in: path), state.kind, at: path)
        }
    }

    func confirmSkip() {
        guard let state = status.operation, let path = worktreePath else { return }
        confirmation = Confirmation(
            title: state.subject.map { String(localized: "Skip the commit “\($0)”?") } ?? String(localized: "Skip this commit?"),
            message: String(localized: "It won’t be on the branch, and any fixes you made for it will be lost.") + "\n\n"
                + String(localized: "After the \(state.kind.name) finishes, ⌘Z brings back the original branch."),
            button: "Skip"
        ) { [self] in
            guard worktreePath == path else { return }
            enqueue(String(localized: "Couldn’t skip the commit")) { [self] client, path in
                finish(try await client.skipOperation(state, in: path), state.kind, at: path)
            }
        }
    }

    /// 競合の印が残っているときだけ確認する
    func markResolved(_ files: [WorkingFile]) {
        let files = files.filter(\.isConflicted)
        guard !files.isEmpty, let path = worktreePath else { return }
        let marked = client.filesWithMarkers(files, in: path)
        guard let first = marked.first else { return markResolvedNow(files) }
        let name = (first as NSString).lastPathComponent
        confirmation = Confirmation(
            title: marked.count == 1 ? String(localized: "“\(name)” still has conflict markers") : String(localized: "\(marked.count) files still have conflict markers"),
            message: String(localized: "Lines such as <<<<<<< and >>>>>>> will stay in the file."),
            button: String(localized: "Mark as Resolved")) { [self] in if worktreePath == path { markResolvedNow(files) } }
    }

    private func markResolvedNow(_ files: [WorkingFile]) {
        enqueue(String(localized: "Couldn’t mark as resolved")) { [self] client, path in
            record(try await client.markResolved(files, in: path), at: path)
        }
    }

    // MARK: やめる

    /// 直しかけのものが消えるときだけ確認する
    func abortOperation() {
        guard let kind = status.operation?.kind else { return }
        let failure = String(localized: "Couldn’t abort the \(kind.name)")
        enqueue(failure) { [self] client, path in
            guard statuses[path]?.operation?.kind == kind else { return }
            guard await client.abortLosesWork(kind, in: path) else { return try await abort(kind, client, path) }
            confirmation = Confirmation(
                title: String(localized: "Abort the \(kind.name)?"),
                message: String(localized: "Goes back to how the branch was before the \(kind.name). Files you fixed along the way will be lost. You can’t undo this."),
                button: "Abort"
            ) { [self] in
                if worktreePath == path { enqueue(failure) { [self] in try await abort(kind, $0, $1) } }
            }
        }
    }

    private func abort(_ kind: OperationState.Kind, _ client: GitClient, _ path: String) async throws {
        try await client.abortOperation(kind, in: path)
        show(toast: String(localized: "Went back to before the \(kind.name)"))
    }
}

extension OperationState.Kind {
    /// 文の中に入れる名前。日本語では、うしろに空ける空白も含む（かなで終わる名前には付けない）
    var name: String {
        switch self {
        case .rebase: String(localized: "rebase")
        case .fixup: String(localized: "fixup integration")
        case .merge: String(localized: "merge")
        case .cherryPick: String(localized: "cherry-pick")
        case .revert: String(localized: "revert")
        }
    }
}

// MARK: Cherry-pick / Revert

/// 履歴の右クリックメニューに出す Revert
struct RevertItem {
    let title: String
    let isEnabled: Bool
    let action: () -> Void
}

extension AppModel {
    private enum Position { case inside, outside, mixed }

    /// 今のブランチにあるコミットか。調べ終わっていないときなど、わからなければ nil
    private func position(of commits: [Commit]) -> Position? {
        guard case .ref = sidebarItem, status.branch != nil, let head = status.head,
              notInHead.head == head, !commits.isEmpty else { return nil }
        let outside = commits.count { notInHead.shas.contains($0.sha) }
        return outside == 0 ? .inside : outside == commits.count ? .outside : .mixed
    }

    /// 今のブランチの行に落とせる。できないコミットも受け取り、落としたときに理由を伝える
    func canCherryPick(_ item: DragItem, onto target: Branch) -> Bool {
        guard case .commits(let commits) = item, target.isHead else { return false }
        return position(of: commits) != nil
    }

    /// 始める前にわかる、Cherry-pick できない理由
    func cherryPickProblem(_ commits: [Commit]) -> String? {
        guard let position = position(of: commits), let branch = status.branch else { return nil }
        return switch position {
        case .inside: String(localized: "The selected commits are already on “\(branch)”.")
        case .mixed: String(localized: "Some of the selected commits are already on “\(branch)”. Drag only the other commits.")
        // どちらの親を基準にするか決められない
        case .outside where commits.contains { $0.parents.count > 1 }: String(localized: "Merge commits can’t be cherry-picked. Drag only the other commits.")
        case .outside: nil
        }
    }

    func cherryPick(_ commits: [Commit]) {
        guard position(of: commits) != nil else { return }
        if let problem = cherryPickProblem(commits) { failure = Failure(title: String(localized: "Couldn’t cherry-pick"), message: problem) }
        else { pick(commits, .cherryPick) }
    }

    func revertItem(for commits: [Commit]) -> RevertItem? {
        guard status.operation == nil, position(of: commits) == .inside, let branch = status.branch else { return nil }
        // 押せない理由を見せる
        let hasMerge = commits.contains { $0.parents.count > 1 }
        return RevertItem(title: hasMerge ? String(localized: "Revert (Merge Commit)") : String(localized: "Revert on “\(branch)”"),
                          isEnabled: !hasMerge) { [self] in pick(commits, .revert) }
    }

    /// commits は、履歴に出ている順
    func pick(_ commits: [Commit], _ action: PickAction) {
        enqueue(action == .cherryPick ? String(localized: "Couldn’t cherry-pick") : String(localized: "Couldn’t revert")) { [self] client, path in
            finish(try await client.pick(commits, action, in: path), action == .cherryPick ? .cherryPick : .revert, at: path)
        }
    }
}
