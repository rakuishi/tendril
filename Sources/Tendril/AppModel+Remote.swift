import SwiftUI
import TendrilCore

enum RemoteAction { case fetch, pull, push }

// MARK: リモートとのやりとり

extension AppModel {
    func canPush(force: Bool) -> Bool {
        remoteAction == nil && status.branch != nil && status.head != nil && (pushNeed == .push || (force && pushNeed == .forceOnly))
    }
    var canPull: Bool {
        remoteAction == nil && status.upstream != nil && refs.locals.first(where: \.isHead)?.isUpstreamGone == false
    }

    /// 一度に 1 つだけ動かす。フェッチは手元の変更とぶつからないので、ほかの操作を待たせない
    private func start(_ action: RemoteAction, failure: String, _ work: @escaping @MainActor (GitClient, String) async throws -> Void) {
        guard remoteAction == nil, let path = operablePath, let repository else { return }
        remoteAction = action
        let client = client, background = backgroundFetch
        let previous = action == .fetch ? nil : operationTask
        background?.cancel()
        let task = Task {
            await previous?.value
            await background?.value
            do {
                try Task.checkCancellation()
                try await work(client, path)
            } catch is CancellationError {
                show(toast: String(localized: "Stopped"), .note)
            } catch {
                reportFailure(failure, error)
            }
            remoteAction = nil
            lastFetches[repository.path] = .now
            if worktreePath == path { refresh(); loadPullRequests() }
            // 中止したあとでも読み直せるよう、別の Task にする
            Task { await refreshStatuses(of: repository) }
        }
        remoteTask = task
        if action != .fetch { operationTask = task }
    }

    func stopRemoteAction() { remoteTask?.cancel() }

    /// 一覧と状態を読み直し、リモートの最新の状態も取得する
    func reload() {
        rescan()
        start(.fetch, failure: String(localized: "Couldn’t fetch")) { [self] client, path in
            guard await client.hasRemote(in: path) else { return }
            try await client.fetch(in: path)
            show(toast: String(localized: "Fetched"))
        }
    }

    func pull(evenIfRewritten: Bool = false) {
        guard canPull else { return }
        start(.pull, failure: String(localized: "Couldn’t finish the pull")) { [self] client, path in
            let result = try await client.pull(evenIfRewritten: evenIfRewritten, in: path)
            if [.updated, .changesConflicted, .stopped].contains(result) { amendMessages[path] = nil }
            switch result {
            case .rewritten(let target):
                guard worktreePath == path else { return }
                confirmation = Confirmation(
                    title: String(localized: "Force push instead of pulling?"),
                    message: String(localized: "“\(target.name)” only has the commits from before you amended or rebased. Pulling brings them back and may cause conflicts. A force push replaces them with yours.")
                        + "\n\n" + String(localized: "You can undo a force push with ⌘Z until you quit the app."),
                    button: "Force Push",
                    alternative: (String(localized: "Pull Anyway"), { [self] in if worktreePath == path { pull(evenIfRewritten: true) } })
                ) { [self] in if worktreePath == path { push(to: target, force: true) } }
            case .upToDate: show(toast: String(localized: "Already up to date"), .note)
            case .updated: show(toast: String(localized: "Pulled"))
            case .changesConflicted:
                reportConflictedChanges(String(localized: "The pull finished. Fix the conflicted files.\nYour original changes are also in the stash “autostash”."), at: path)
            case .stopped: reportStopped(.rebase, at: path)
            }
        }
    }

    func push(force: Bool) {
        guard canPush(force: force), let path = operablePath else { return }
        Task {
            let target: PushTarget
            do { target = try await client.pushTarget(in: path) } catch {
                return reportFailure(String(localized: "Couldn’t push"), error)
            }
            // 調べられなくても、ふつうのプッシュはできるようにする
            let plan = try? await client.fixupPlan(for: target, in: path)
            guard worktreePath == path else { return }
            if let plan {
                offerIntegration(plan, target: target, force: force, at: path)
            } else if force {
                confirmation = Confirmation(
                    title: String(localized: "Force push to “\(target.name)”?"),
                    message: String(localized: "Replaces the remote branch with yours. Commits that are only on the remote will be removed from it.")
                        + "\n\n" + String(localized: "You can undo this with ⌘Z until you quit the app."),
                    button: "Force Push") { [self] in if worktreePath == path { push(to: target, force: true) } }
            } else if let upstream = target.replacedUpstream {
                confirmation = Confirmation(
                    title: String(localized: "Push to “\(target.name)”?"),
                    message: String(localized: "This branch tracks “\(upstream)”, which has a different name. After pushing, it will track “\(target.name)” instead. “\(upstream)” won’t change."),
                    button: "Push") { [self] in if worktreePath == path { push(to: target, force: false) } }
            } else {
                push(to: target, force: false)
            }
        }
    }

    /// plan があれば、Fixup を統合してから送る
    func push(to target: PushTarget, force: Bool, integrating plan: FixupPlan? = nil) {
        start(.push, failure: String(localized: "Couldn’t push")) { [self] client, path in
            // 確認の間にブランチが変わっていたら、別のブランチを送ってしまう
            guard try await client.pushTarget(in: path) == target else { return }
            if let plan {
                guard try await integrate(plan, client, at: path) else { return }
                try Task.checkCancellation()
            }
            switch try await client.push(target, force: force, in: path) {
            case .upToDate: show(toast: String(localized: "Already up to date"), .note)
            case .pushed: show(toast: String(localized: "Pushed to “\(target.name)”"))
            case .forced(let entry):
                record(entry, at: path)
                show(toast: String(localized: "Force pushed to “\(target.name)”"))
            }
        }
    }

    /// デフォルトブランチは消せない
    func isDefault(_ branch: Branch) -> Bool {
        let name = RefSnapshot.localName(ofRemote: branch.name)
        return refs.defaultBranch(ofRemote: String(branch.name.dropLast(name.count + 1))) == name
    }

    /// ほかの人にも影響するので、必ず確認する
    func confirmDeleteRemote(_ branch: Branch) {
        guard remoteAction == nil, let path = operablePath else { return }
        Task {
            let loose: Int
            do { loose = try await client.looseCommitCount(ofRemote: branch, in: path) } catch {
                return reportFailure(String(localized: "Couldn’t delete “\(branch.name)”"), error)
            }
            guard worktreePath == path else { return }
            let message = String(localized: "Other people won’t be able to use this branch anymore. Your local branches won’t change.")
            var warnings: [String] = []
            if loose == 1 { warnings.append(String(localized: "It has 1 commit that isn’t on any other branch.")) }
            if loose > 1 { warnings.append(String(localized: "It has \(loose) commits that aren’t on any other branch.")) }
            if let pullRequest = openPullRequest(from: branch) {
                warnings.append(String(localized: "The open pull request #\(String(pullRequest.number)) will be closed. ⌘Z won’t reopen it."))
            }
            confirmation = Confirmation(
                title: String(localized: "Delete “\(branch.name)” from the remote?"),
                message: [message, warnings.joined(separator: "\n"), String(localized: "You can undo this with ⌘Z until you quit the app.")]
                    .filter { !$0.isEmpty }.joined(separator: "\n\n"),
                button: String(localized: "Delete Remote Branch")
            ) { [self] in
                guard worktreePath == path else { return }
                start(.push, failure: String(localized: "Couldn’t delete “\(branch.name)”")) { [self] client, path in
                    record(try await client.deleteRemoteBranch(branch, in: path), at: path)
                    show(toast: String(localized: "Deleted “\(branch.name)”"))
                }
            }
        }
    }

    /// リモートを書き換えた操作の取り消しも、また書き換えることになるので必ず確認する
    func confirmPushUndo(_ entry: UndoEntry, _ direction: UndoDirection, branch: String, at path: String) {
        let (title, message) = switch (entry.deletesRemoteBranch, direction) {
        case (false, .undo): (String(localized: "Undo the force push to “\(branch)”?"),
                              String(localized: "Puts the remote branch back to how it was before the force push. Your local branch won’t change."))
        case (false, .redo): (String(localized: "Force push to “\(branch)” again?"),
                              String(localized: "Replaces the remote branch with the one you force pushed."))
        case (true, .undo): (String(localized: "Restore “\(branch)” on the remote?"),
                             String(localized: "Pushes the deleted branch again. Closed pull requests won’t reopen."))
        case (true, .redo): (String(localized: "Delete “\(branch)” from the remote again?"),
                             String(localized: "Other people won’t be able to use this branch anymore. Your local branches won’t change."))
        }
        confirmation = Confirmation(
            title: title, message: message,
            button: direction == .undo ? String(localized: "Undo") : String(localized: "Redo")
        ) { [self] in
            guard worktreePath == path else { return }
            start(.push, failure: Self.failure(direction)) { [self] client, path in
                guard undoHistories[path]?.next(direction)?.id == entry.id else { return }
                try await client.apply(entry, direction, in: path)
                undoHistories[path]?.move(direction)
                show(toast: direction == .undo ? String(localized: "Undid “\(entry.title)”") : String(localized: "Redid “\(entry.title)”"))
            }
        }
    }

    // MARK: 裏でのフェッチ

    /// 選んでいるリポジトリだけを、決めた間隔でフェッチする。失敗しても知らせず、次の回にまた試す
    func startBackgroundFetch() {
        Task {
            while true {
                try? await Task.sleep(for: .seconds(15))
                fetchInBackgroundIfNeeded()
            }
        }
    }

    private func fetchInBackgroundIfNeeded() {
        guard remoteAction == nil, backgroundFetch == nil, let path = worktreePath, let repository else { return }
        if let last = lastFetches[repository.path], .now - last < .seconds(300) { return }
        lastFetches[repository.path] = .now
        let client = client
        let task = Task {
            if await client.hasRemote(in: path), !Task.isCancelled {
                try? await client.fetch(background: true, in: path)
                await refreshStatuses(of: repository)
                if worktreePath == path { refresh(); loadPullRequests() }
            }
            backgroundFetch = nil
        }
        backgroundFetch = task
        // つながらないリモートを待ち続けない
        Task {
            try? await Task.sleep(for: .seconds(60))
            task.cancel()
        }
    }
}

// MARK: ツールバー

/// 再読み込み（フェッチを兼ねる）と、Pull / Push。実行中は、そのボタンに進行を出す（中止はメニューから）
struct RemoteToolbar: ToolbarContent {
    let model: AppModel

    var body: some ToolbarContent {
        ToolbarItemGroup {
            Button { model.reload() } label: {
                RemoteLabel(title: String(localized: "Reload and Fetch"), icon: .fetch, showsTitle: false, isRunning: model.remoteAction == .fetch)
            }
            .disabled(model.remoteAction != nil)
            .help("Reload and fetch from the remote (⌘R)")
        }
        // 再読み込みと Pull / Push を、別のまとまりに分ける
        if #available(macOS 26, *) { ToolbarSpacer(.fixed) }
        ToolbarItemGroup {
            Button { model.pull() } label: {
                RemoteLabel(title: "Pull", icon: .pull, count: model.status.behind, isRunning: model.remoteAction == .pull)
            }
            .disabled(!model.canPull)
            .help("Brings in remote commits and places yours on top (rebase)")
            PushButton(model: model)
        }
    }
}

/// ⌥ を押している間は、フォースプッシュに変わる
private struct PushButton: View {
    let model: AppModel
    @State private var isForce = false

    var body: some View {
        Button { model.push(force: NSEvent.modifierFlags.contains(.option)) } label: {
            RemoteLabel(title: isForce ? "Force Push" : "Push", icon: isForce ? .warning : .push,
                        count: model.status.ahead, isRunning: model.remoteAction == .push)
        }
        .disabled(!model.canPush(force: isForce))
        .help("Hold ⌥ to force push")
        .onModifierKeysChanged(mask: .option) { isForce = $1.contains(.option) }
    }
}

private struct RemoteLabel: View {
    let title: String
    let icon: Icon
    var count = 0
    var showsTitle = true
    let isRunning: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(icon: icon)
                .opacity(isRunning ? 0 : 1)
                .overlay { if isRunning { ProgressView().controlSize(.small) } }
            // 数字は名前より小さい。中央でそろえると、⌥ で名前が変わったときに上下へ動くので、文字の下端でそろえる
            if showsTitle {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(verbatim: title)
                    if count > 0 { Text(verbatim: "\(count)").font(.callout.monospacedDigit()) }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(count > 0 ? "\(title), \(count)" : title)
    }
}
