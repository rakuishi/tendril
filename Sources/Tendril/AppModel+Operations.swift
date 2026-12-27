import AppKit
import TendrilCore

/// 実行前の確認
struct Confirmation {
    let title: String
    let message: String
    let button: String
    /// 代わりに選べるもう 1 つの操作
    var alternative: (button: String, action: @MainActor () -> Void)?
    let action: @MainActor () -> Void
}

/// 作業場所ごとの、取り消せる操作の記録。アプリを閉じたら消える
struct UndoHistory {
    private(set) var done: [UndoEntry] = []
    private(set) var undone: [UndoEntry] = []

    mutating func record(_ entry: UndoEntry) {
        done.append(entry)
        if done.count > 100 { done.removeFirst() }
        undone = []
    }
    func next(_ direction: UndoDirection) -> UndoEntry? { direction == .undo ? done.last : undone.last }
    mutating func move(_ direction: UndoDirection) {
        if direction == .undo { undone.append(done.removeLast()) } else { done.append(undone.removeLast()) }
    }
}

// MARK: 変更を伴う操作

extension AppModel {
    /// 続けて操作しても git がぶつからないよう、1 つずつ順番に行う
    func enqueue(_ work: @escaping @MainActor (GitClient, String) async throws -> Void) {
        guard let path = worktreePath else { return }
        let previous = operationTask, client = client
        operationTask = Task {
            await previous?.value
            do { try await work(client, path) } catch { report(error) }
            if worktreePath == path { refresh() }
        }
    }

    func record(_ entry: UndoEntry?, at path: String) {
        if let entry { undoHistories[path, default: UndoHistory()].record(entry) }
    }

    // MARK: ステージ

    func setStaged(_ isStaged: Bool, _ targets: [WorkingFile]) {
        let targets = targets.filter { $0.canToggle && (isStaged ? $0.unstaged != nil : $0.staged != nil) }
        guard !targets.isEmpty else { return }
        enqueue { [self] client, path in
            record(isStaged ? try await client.stage(targets, in: path) : try await client.unstage(targets, in: path), at: path)
        }
    }

    var selectedFiles: [WorkingFile] { files.filter { selectedPaths.contains($0.path) } }

    /// 選んでいるファイルのチェックを切り替える（Return / Space キー）
    func toggleSelectedFiles() { toggle(selectedFiles) }

    func toggleAllFiles() {
        if sidebarItem == .workingCopy { toggle(files) }
    }

    /// すべてステージ済みなら解除し、そうでなければすべてステージする
    func toggle(_ files: [WorkingFile]) {
        let targets = files.filter(\.canToggle)
        setStaged(targets.contains { $0.unstaged != nil }, targets)
    }

    func perform(_ action: LineAction) {
        enqueue { [self] client, path in
            record(try await client.apply(action.operation, lines: action.lines, of: action.file, in: path), at: path)
        }
    }

    // MARK: 破棄

    func confirmDiscard(_ files: [WorkingFile]) {
        let files = files.filter(\.canToggle)
        guard let first = files.first else { return }
        let name = (first.path as NSString).lastPathComponent
        let new = files.count { [.added, .copied, .untracked].contains($0.change.kind) }
        confirmation = Confirmation(
            title: files.count == 1 ? String(localized: "Discard changes in “\(name)”?") : String(localized: "Discard changes in \(files.count) files?"),
            message: (new == 0 ? String(localized: "Goes back to the last commit, including staged changes.")
                : files.count == 1 ? String(localized: "This is a new file, so the file itself will be deleted.")
                : String(localized: "Goes back to the last commit, including staged changes. New files (\(new)) will be deleted."))
                + "\n" + String(localized: "You can undo this with ⌘Z until you quit the app."),
            button: "Discard"
        ) { [self] in
            enqueue { [self] client, path in record(try await client.discard(files, in: path), at: path) }
        }
    }

    // MARK: コミット

    var commitMessage: String {
        get { worktreePath.flatMap { drafts[$0] } ?? "" }
        set {
            guard let path = worktreePath, newValue != commitMessage else { return }
            drafts[path] = newValue.isEmpty ? nil : newValue
        }
    }
    /// 入力欄では 1 行目と本文を分けて扱う。保存とコミットは、空行をはさんだ 1 つの文章で行う
    var commitSubject: String {
        get { Self.split(commitMessage).subject }
        set { setMessage(subject: newValue, body: commitBody) }
    }
    var commitBody: String {
        get { Self.split(commitMessage).body }
        set { setMessage(subject: commitSubject, body: newValue) }
    }
    private func setMessage(subject: String, body: String) {
        // 件名に複数行を貼り付けたら、2 行目からは本文に回す
        let pasted = Self.split(subject)
        let body = [pasted.body, body].filter { !$0.isEmpty }.joined(separator: "\n")
        commitMessage = body.isEmpty ? pasted.subject : pasted.subject + "\n\n" + body
    }
    private static func split(_ message: String) -> (subject: String, body: String) {
        guard let end = message.firstIndex(where: \.isNewline) else { return (message, "") }
        let rest = message[message.index(after: end)...]
        return (String(message[..<end]), String(rest.first?.isNewline == true ? rest.dropFirst() : rest))
    }

    var isAmending: Bool { worktreePath.map { amendMessages[$0] != nil } ?? false }

    var canCommit: Bool {
        !isCommitting && !commitSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && (isAmending || !status.staged.isEmpty) && !status.unstaged.contains { $0.kind == .conflicted }
    }

    /// 入力欄が空なら、直前のコミットのメッセージを入れる。オフにしたとき、書き換えていなければ取り除く
    func setAmending(_ isOn: Bool) {
        guard let path = worktreePath, isOn != isAmending else { return }
        guard isOn else {
            return endAmending(at: path)
        }
        amendMessages[path] = ""
        Task {
            do {
                let message = try await client.headMessage(in: path)
                guard amendMessages[path] != nil else { return }
                amendMessages[path] = message
                if drafts[path] == nil { drafts[path] = message }
            } catch {
                amendMessages[path] = nil
                report(error)
            }
        }
    }

    /// 切り替えると直前のコミットが変わるので、Amend もやめる
    func endAmending(at path: String) {
        guard let message = amendMessages[path] else { return }
        if drafts[path] == message { drafts[path] = nil }
        amendMessages[path] = nil
    }

    func commitStaged() {
        guard canCommit, let path = worktreePath else { return }
        guard isAmending, let head = status.head else { return commit(amend: false) }
        Task {
            guard await client.isPushed(head, in: path) else { return commit(amend: true) }
            confirmation = Confirmation(
                title: String(localized: "Amend a pushed commit?"),
                message: String(localized: "The last commit is already on the remote. If you amend it, the next push must be a force push, which overwrites the remote."),
                button: "Amend") { [self] in if worktreePath == path { commit(amend: true) } }
        }
    }

    private func commit(amend: Bool) {
        guard canCommit else { return }
        let message = commitMessage
        isCommitting = true
        PaneController.current?.leaveDiff()
        enqueue { [self] client, path in
            defer { isCommitting = false }
            do {
                record(try await client.commit(message: message, amend: amend, in: path), at: path)
            } catch let error as GitError {
                return reportFailure(String(localized: "Couldn’t commit. Your changes and message are still here."), error)
            }
            amendMessages[path] = nil
            if drafts[path] == message { drafts[path] = nil }
        }
    }

    /// アプリの中では解決しない失敗。理由を見せて、ターミナルで続けられるようにする
    func reportFailure(_ summary: String, _ error: Error) {
        var detail = error.localizedDescription
        if let error = error as? GitError {
            // フックの出力は最後のほうに理由があることが多い
            detail = error.stderr.split(separator: "\n").suffix(12).joined(separator: "\n")
            if detail.isEmpty { detail = String(localized: "Exit code \(Int(error.exitCode))") }
        }
        errorOffersTerminal = true
        errorMessage = summary + "\n\n" + detail
    }

    // MARK: スタッシュ

    /// 最初のコミットの前と競合中は、git がスタッシュを作れない
    var canStash: Bool {
        status.isDirty && status.head != nil && !status.unstaged.contains { $0.kind == .conflicted }
    }

    func stashChanges(message: String) {
        enqueue { [self] client, path in
            record(try await client.stashChanges(message: message, in: path), at: path)
            show(toast: String(localized: "Stashed the changes"))
        }
    }

    func applyStash(_ stash: Stash) {
        enqueue { [self] client, path in
            do {
                record(try await client.applyStash(stash, in: path), at: path)
            } catch where !(error is CancellationError) {
                return reportFailure(String(localized: "Couldn’t apply the stash. Your files and the stash were not changed."), error)
            }
            // 戻した変更が見えるようにする
            if worktreePath == path { select(sidebar: .workingCopy) }
            show(toast: String(localized: "Applied the stash"))
        }
    }

    func confirmDrop(_ stash: Stash) {
        confirmation = Confirmation(
            title: String(localized: "Drop “\(stash.message)”?"),
            message: String(localized: "The changes in this stash will be deleted.") + "\n"
                + String(localized: "You can undo this with ⌘Z until you quit the app."),
            button: "Drop"
        ) { [self] in
            enqueue { [self] client, path in record(try await client.dropStash(stash, in: path), at: path) }
        }
    }

    // MARK: Rebase

    /// 直しかけのものが消えるときだけ確認する
    func abortRebase() {
        enqueue { [self] client, path in
            guard statuses[path]?.rebase != nil else { return }
            guard await client.abortLosesWork(in: path) else { return try await abortRebase(client, path) }
            confirmation = Confirmation(
                title: String(localized: "Abort the rebase?"),
                message: String(localized: "Goes back to how the branch was before the rebase. Files you fixed during the rebase will be lost. You can’t undo this."),
                button: "Abort"
            ) { [self] in
                if worktreePath == path { enqueue { [self] in try await abortRebase($0, $1) } }
            }
        }
    }

    private func abortRebase(_ client: GitClient, _ path: String) async throws {
        do { try await client.abortRebase(in: path) } catch let error as GitError {
            return reportFailure(String(localized: "Couldn’t abort the rebase."), error)
        }
        show(toast: String(localized: "Went back to before the rebase"))
    }

    // MARK: 取り消し・やり直し

    /// メニューから呼ぶ。文字の入力中は、まず文字の取り消しに使う
    func undoFromMenu(_ direction: UndoDirection) {
        if let text = NSApp.keyWindow?.firstResponder as? NSTextView, let manager = text.undoManager {
            if direction == .undo, manager.canUndo { return manager.undo() }
            if direction == .redo, manager.canRedo { return manager.redo() }
        }
        applyUndo(direction)
    }

    private func applyUndo(_ direction: UndoDirection, confirmed: UndoEntry.ID? = nil) {
        enqueue { [self] client, path in
            guard let entry = undoHistories[path]?.next(direction) else {
                return show(toast: direction == .undo ? String(localized: "Nothing to undo") : String(localized: "Nothing to redo"))
            }
            if let confirmed, confirmed != entry.id { return }
            if let branch = entry.pushedBranch { return confirmPushUndo(entry, direction, branch: branch, at: path) }
            if confirmed == nil, entry.movesHead, await client.removesPushedCommit(entry, direction, in: path) {
                confirmation = Confirmation(
                    title: String(localized: "Remove a pushed commit from this branch?"),
                    message: String(localized: "The commit from “\(entry.title)” is already on the remote. If you continue, the next push must be a force push, which overwrites the remote."),
                    button: direction == .undo ? String(localized: "Undo") : String(localized: "Redo")
                ) { [self] in if worktreePath == path { applyUndo(direction, confirmed: entry.id) } }
                return
            }
            try await client.apply(entry, direction, in: path)
            undoHistories[path]?.move(direction)
            if entry.movesHead { amendMessages[path] = nil }
            if entry.switchesBranch { endAmending(at: path) }
            if entry.changesRefs { await reloadRepository(at: path) }
            // コミットを取り消したら、メッセージを入力欄に戻す
            if let message = entry.message {
                if direction == .undo, drafts[path] == nil { drafts[path] = message }
                if direction == .redo, drafts[path] == message { drafts[path] = nil }
            }
            show(toast: direction == .undo ? String(localized: "Undid “\(entry.title)”")
                : String(localized: "Redid “\(entry.title)”"))
        }
    }

    func show(toast text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { toast = nil }
        }
    }
}
