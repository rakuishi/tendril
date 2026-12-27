import Foundation
import TendrilCore

// MARK: Rebase

extension AppModel {
    // MARK: 始める

    /// 手元のブランチだけを、ほかのブランチの上に載せ直せる
    func canRebase(_ item: DragItem, onto target: Branch) -> Bool {
        guard case .branch(let branch) = item, status.rebase == nil else { return false }
        return !branch.isRemote && branch.refName != target.refName
    }

    /// 落とす場所を間違えても始まらないよう、確認する
    func offerRebase(_ item: DragItem, onto target: Branch) {
        guard case .branch(let branch) = item, let path = worktreePath else { return }
        if branch.worktreePath != nil && !branch.isHead {
            failure = Failure(title: String(localized: "Couldn’t rebase “\(branch.name)”"),
                              message: String(localized: "This branch is checked out in another Worktree. Rebase it from there."))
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
            finish(try await client.rebase(onto: target.refName, in: path), at: path)
        }
    }

    private func finish(_ result: RebaseResult, at path: String) {
        switch result {
        case .upToDate: show(toast: String(localized: "Already up to date"))
        case .finished(let entry):
            record(entry, at: path)
            endAmending(at: path)
            show(toast: String(localized: "Finished the rebase"))
        case .changesConflicted(let entry):
            record(entry, at: path)
            endAmending(at: path)
            reportConflictedChanges(String(localized: "The rebase finished. Fix the conflicted files.\nYour original changes are also in the stash “autostash”."), at: path)
        case .stopped:
            endAmending(at: path)
            reportStoppedRebase(at: path)
        }
    }

    /// 次にすることは、②の上のバナーに出る
    func reportStoppedRebase(at path: String) {
        showConflicts(at: path)
        show(toast: String(localized: "The rebase stopped because of conflicts"))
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

    var canContinueRebase: Bool { status.rebase != nil && status.conflictCount == 0 }

    func continueRebase() {
        guard canContinueRebase, let state = status.rebase else { return }
        enqueue(String(localized: "Couldn’t continue the rebase")) { [self] client, path in
            finish(try await client.continueRebase(state, in: path), at: path)
        }
    }

    func confirmSkip() {
        guard let state = status.rebase, let path = worktreePath else { return }
        confirmation = Confirmation(
            title: state.subject.map { String(localized: "Skip the commit “\($0)”?") } ?? String(localized: "Skip this commit?"),
            message: String(localized: "It won’t be on the branch, and any fixes you made for it will be lost.") + "\n\n"
                + String(localized: "After the rebase finishes, ⌘Z brings back the original branch."),
            button: "Skip"
        ) { [self] in
            guard worktreePath == path else { return }
            enqueue(String(localized: "Couldn’t skip the commit")) { [self] client, path in
                finish(try await client.skipRebase(state, in: path), at: path)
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
    func abortRebase() {
        let failure = String(localized: "Couldn’t abort the rebase")
        enqueue(failure) { [self] client, path in
            guard statuses[path]?.rebase != nil else { return }
            guard await client.abortLosesWork(in: path) else { return try await abortRebase(client, path) }
            confirmation = Confirmation(
                title: String(localized: "Abort the rebase?"),
                message: String(localized: "Goes back to how the branch was before the rebase. Files you fixed during the rebase will be lost. You can’t undo this."),
                button: "Abort"
            ) { [self] in
                if worktreePath == path { enqueue(failure) { [self] in try await abortRebase($0, $1) } }
            }
        }
    }

    private func abortRebase(_ client: GitClient, _ path: String) async throws {
        try await client.abortRebase(in: path)
        show(toast: String(localized: "Went back to before the rebase"))
    }
}
