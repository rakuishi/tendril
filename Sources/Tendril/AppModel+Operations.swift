import AppKit
import TendrilCore

/// 実行前の確認
struct Confirmation {
    let title: String
    let message: String
    let button: String
    /// 取り戻しにくい操作なら、ボタンを赤くする
    var isDestructive = true
    /// 代わりに選べるもう 1 つの操作
    var alternative: (button: String, action: @MainActor () -> Void)?
    var isAlternativeDestructive = false
    let action: @MainActor () -> Void
}

/// エラーの画面に出す内容
struct Failure {
    /// 何ができなかったか
    let title: String
    /// 理由と、次にすること
    let message: String
    var offersTerminal = false
}

/// 作業場所ごとの、取り消せる操作の記録。アプリを閉じたら消える
struct UndoHistory {
    private(set) var done: [UndoEntry] = []
    private(set) var undone: [UndoEntry] = []
    /// Rebase の途中で行ったもの。Rebase が先に進むと戻せなくなる
    private var duringRebase: Set<UndoEntry.ID> = []

    mutating func record(_ entry: UndoEntry, duringRebase isDuringRebase: Bool) {
        if isDuringRebase { duringRebase.insert(entry.id) }
        done.append(entry)
        if done.count > 100 { done.removeFirst() }
        undone = []
    }
    /// 残しておくと、その前の操作まで戻せなくなる
    mutating func forgetRebaseSteps() {
        guard !duringRebase.isEmpty else { return }
        done.removeAll { duringRebase.contains($0.id) }
        undone.removeAll { duringRebase.contains($0.id) }
        duringRebase = []
    }
    func next(_ direction: UndoDirection) -> UndoEntry? { direction == .undo ? done.last : undone.last }
    mutating func move(_ direction: UndoDirection) {
        if direction == .undo { undone.append(done.removeLast()) } else { done.append(undone.removeLast()) }
    }
}

// MARK: 変更を伴う操作

extension AppModel {
    /// 続けて操作しても git がぶつからないよう、1 つずつ順番に行う。
    /// 失敗したら、failure を題名にして理由を出す。note には、変わっていないものなど、安心してよいことを書く
    func enqueue(_ failure: String, note: String? = nil, _ work: @escaping @MainActor (GitClient, String) async throws -> Void) {
        guard let path = operablePath else { return }
        let previous = operationTask, client = client
        operationTask = Task {
            await previous?.value
            do { try await work(client, path) } catch { reportFailure(failure, error, note: note) }
            if worktreePath == path { refresh() }
        }
    }

    func record(_ entry: UndoEntry?, at path: String) {
        guard let entry else { return }
        undoHistories[path, default: UndoHistory()].record(entry, duringRebase: statuses[path]?.operation != nil && !entry.isRebase)
    }

    // MARK: ステージ

    func setStaged(_ isStaged: Bool, _ targets: [WorkingFile]) {
        if isStaged { markResolved(targets) }
        let targets = targets.filter { $0.canToggle && (isStaged ? $0.unstaged != nil : $0.staged != nil) }
        guard !targets.isEmpty else { return }
        enqueue(isStaged ? String(localized: "Couldn’t stage") : String(localized: "Couldn’t unstage")) { [self] client, path in
            record(isStaged ? try await client.stage(targets, in: path) : try await client.unstage(targets, in: path), at: path)
        }
    }

    var selectedFiles: [WorkingFile] { files.filter { selectedPaths.contains($0.path) } }

    /// 選んでいるファイルのチェックを切り替える（Return / Space キー）
    func toggleSelectedFiles() { toggle(selectedFiles) }

    func toggleAllFiles() {
        if sidebarItem == .changes { toggle(files) }
    }

    /// すべてステージ済みなら解除し、そうでなければすべてステージする
    func toggle(_ files: [WorkingFile]) {
        let targets = files.filter(\.canCheck)
        setStaged(targets.contains { $0.unstaged != nil }, targets)
    }

    func perform(_ action: LineAction) {
        let failure = switch action.operation {
        case .stage: String(localized: "Couldn’t stage")
        case .unstage: String(localized: "Couldn’t unstage")
        case .discard: String(localized: "Couldn’t discard")
        }
        enqueue(failure) { [self] client, path in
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
                + "\n\n" + String(localized: "You can undo this with ⌘Z until you quit the app."),
            button: "Discard"
        ) { [self] in
            enqueue(String(localized: "Couldn’t discard")) { [self] client, path in record(try await client.discard(files, in: path), at: path) }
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
        let isMerging = status.operation?.kind == .merge
        guard !isCommitting, status.operation == nil || isMerging, status.conflictCount == 0 else { return false }
        if fixupTarget != nil { return !status.staged.isEmpty }
        return !commitSubject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (isAmending || isMerging || !status.staged.isEmpty)
    }

    /// 入力欄が空なら、直前のコミットのメッセージを入れる。オフにしたとき、書き換えていなければ取り除く
    func setAmending(_ isOn: Bool) {
        guard let path = operablePath, isOn != isAmending else { return }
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

    /// 切り替えると直前のコミットが変わるので、Amend と Fixup もやめる
    func endAmending(at path: String) {
        fixupTargets[path] = nil
        guard let message = amendMessages[path] else { return }
        if drafts[path] == message { drafts[path] = nil }
        amendMessages[path] = nil
    }

    func commitStaged() {
        guard canCommit, let path = operablePath else { return }
        if let target = fixupTarget { return commitFixup(target) }
        guard isAmending, let head = status.head else { return commit(amend: false) }
        Task {
            guard await client.isPushed(head, in: path) else { return commit(amend: true) }
            guard operablePath == path else { return }
            confirmation = Confirmation(
                title: String(localized: "Amend a pushed commit?"),
                message: String(localized: "The last commit is already on the remote. If you amend it, the next push must be a force push, which overwrites the remote."),
                button: "Amend") { [self] in if worktreePath == path { commit(amend: true) } }
        }
    }

    private func commit(amend: Bool) {
        guard canCommit, operablePath != nil else { return }
        let message = commitMessage
        isCommitting = true
        PaneController.current?.leaveDiff()
        enqueue(String(localized: "Couldn’t commit"), note: String(localized: "Your changes and message are still here.")) { [self] client, path in
            defer { isCommitting = false }
            record(try await client.commit(message: message, amend: amend, in: path), at: path)
            amendMessages[path] = nil
            if drafts[path] == message { drafts[path] = nil }
        }
    }

    /// 理由を見せる。アプリの中で解決できないものだけ、ターミナルで続けられるようにする
    func reportFailure(_ title: String, _ error: Error, note: String? = nil) {
        if error is CancellationError { return }
        let reason = FailureReason(error)
        failure = Failure(title: title, message: [reason.text, note].compactMap { $0 }.joined(separator: "\n\n"), offersTerminal: reason.offersTerminal)
    }

    // MARK: スタッシュ

    /// 最初のコミットの前と競合中は、git がスタッシュを作れない
    var canStash: Bool {
        status.isDirty && status.head != nil && !status.unstaged.contains { $0.kind == .conflicted }
    }

    func stashChanges(message: String) {
        enqueue(String(localized: "Couldn’t stash the changes")) { [self] client, path in
            record(try await client.stashChanges(message: message, in: path), at: path)
            show(toast: String(localized: "Stashed the changes"))
        }
    }

    func applyStash(_ stash: Stash) {
        enqueue(String(localized: "Couldn’t apply the stash"), note: String(localized: "Your files and the stash were not changed.")) { [self] client, path in
            record(try await client.applyStash(stash, in: path), at: path)
            // 戻した変更が見えるようにする
            if worktreePath == path { select(sidebar: .changes) }
            show(toast: String(localized: "Applied the stash"))
        }
    }

    func confirmDrop(_ stash: Stash) {
        confirmation = Confirmation(
            title: String(localized: "Drop “\(stash.message)”?"),
            message: String(localized: "The changes in this stash will be deleted.") + "\n\n"
                + String(localized: "You can undo this with ⌘Z until you quit the app."),
            button: "Drop"
        ) { [self] in
            enqueue(String(localized: "Couldn’t drop the stash")) { [self] client, path in record(try await client.dropStash(stash, in: path), at: path) }
        }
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

    static func failure(_ direction: UndoDirection) -> String {
        direction == .undo ? String(localized: "Couldn’t undo") : String(localized: "Couldn’t redo")
    }

    private func applyUndo(_ direction: UndoDirection, confirmed: UndoEntry.ID? = nil) {
        enqueue(Self.failure(direction)) { [self] client, path in
            guard let entry = undoHistories[path]?.next(direction) else {
                return show(toast: direction == .undo ? String(localized: "Nothing to undo") : String(localized: "Nothing to redo"), .note)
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
            if let (old, new) = entry.renamedBranch {
                try await followingRename(from: direction == .undo ? new : old, to: direction == .undo ? old : new, at: path) {
                    try await client.apply(entry, direction, in: path)
                }
            } else {
                try await client.apply(entry, direction, in: path)
                if entry.changesRefs { await reloadRepository(at: path) }
            }
            undoHistories[path]?.move(direction)
            if entry.movesHead { amendMessages[path] = nil; fixupTargets[path] = nil }
            if entry.switchesBranch { endAmending(at: path) }
            // コミットを取り消したら、メッセージを入力欄に戻す
            if let message = entry.message {
                if direction == .undo, drafts[path] == nil { drafts[path] = message }
                if direction == .redo, drafts[path] == message { drafts[path] = nil }
            }
            show(toast: direction == .undo ? String(localized: "Undid “\(entry.title)”")
                : String(localized: "Redid “\(entry.title)”"))
        }
    }

    func show(toast text: String, _ kind: Toast.Kind = .done) {
        let toast = Toast(text: text, kind: kind)
        self.toast = toast
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: toast.duration)
            if !Task.isCancelled { self.toast = nil }
        }
    }
}
