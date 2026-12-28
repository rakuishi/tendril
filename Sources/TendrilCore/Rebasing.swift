import Foundation

/// 途中で止まっている操作
public struct OperationState: Equatable, Sendable {
    public enum Kind: Sendable {
        case rebase
        /// Rebase のうち、Fixup を統合しているもの
        case fixup
        case merge, cherryPick, revert
    }

    /// 対象のブランチ。ブランチにいないまま始めたときは nil
    public let branch: String?
    /// 何個目のコミットで止まっているか
    public let step: Int
    public let total: Int
    /// 止まっているコミットの件名
    public var subject: String?
    /// Rebase では載せる先、Merge では取り込むものの名前（origin/main など）
    public var onto: String?
    /// 今のコミットの競合のうち、解決済みにしたファイルの数
    public var resolved = 0
    public var kind = Kind.rebase
    /// Merge で、git が用意したメッセージ
    public var message: String?

    /// 解決済みの数だけが違うものは、同じ場所とみなす
    public func isSamePlace(as other: OperationState?) -> Bool {
        guard let other else { return false }
        return kind == other.kind && branch == other.branch && step == other.step && total == other.total && subject == other.subject
    }
}

public enum OperationResult: Sendable {
    case upToDate
    /// 記録が nil なら、取り消せない
    case finished(UndoEntry?)
    /// 載せ直しは終わったが、退避した変更を戻すときに競合した。変更はスタッシュにも残っている
    case changesConflicted(UndoEntry?)
    /// 途中で止まった。直してから続ける
    case stopped
}

extension GitClient {
    /// ターミナルで始めたものも含む。git が .git に残す記録から読む
    func rebaseState(in worktree: String) async -> OperationState? {
        guard let directory = await rebaseDirectory(in: worktree) else { return nil }
        func read(_ name: String) -> String? {
            (try? String(contentsOfFile: directory + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let isMerge = directory.hasSuffix("rebase-merge")
        let head = read("head-name")
        let subject = try? await line(["log", "-1", "--no-show-signature", "--format=%s", "REBASE_HEAD", "--"], in: worktree)
        let isFixup = ["done", "git-rebase-todo"].contains { read($0)?.split(separator: "\n").contains { $0.hasPrefix("fixup ") } == true }
        return OperationState(branch: head.flatMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : nil },
                           step: read(isMerge ? "msgnum" : "next").flatMap { Int($0) } ?? 0,
                           total: read(isMerge ? "end" : "last").flatMap { Int($0) } ?? 0, subject: subject,
                           onto: await ontoName(read("onto"), in: worktree), resolved: await resolvedCount(in: worktree),
                           kind: isFixup ? .fixup : .rebase)
    }

    /// git は載せる先の SHA しか残さないので、名前は始めたときの履歴から読む
    private func ontoName(_ sha: String?, in worktree: String) async -> String? {
        guard let sha else { return nil }
        let marker = "(start): checkout "
        guard let text = try? await line(["log", "-g", "-n", "1", "--no-show-signature", "--grep-reflog=" + marker, "--format=%H %gs", "HEAD", "--"], in: worktree),
              text.hasPrefix(sha), let range = text.range(of: marker) else { return String(sha.prefix(7)) }
        let name = String(text[range.upperBound...])
        if name.hasPrefix(sha) { return String(sha.prefix(7)) }
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/"] where name.hasPrefix(prefix) { return String(name.dropFirst(prefix.count)) }
        return name
    }

    /// git は、解決済みにしたファイルの元の状態を index に残している
    func resolvedCount(in worktree: String) async -> Int {
        guard let data = try? await runner.run(["ls-files", "--resolve-undo", "-z"], in: worktree) else { return 0 }
        return Set(Parsers.fields(data).compactMap { $0.split(separator: "\t", maxSplits: 1).last }).count
    }

    // MARK: 始める・続ける

    /// 今のブランチを onto（ブランチの正式名）の上に載せ直す。未コミットの変更は、退避してから戻す
    public func rebase(onto: String, in worktree: String) async throws -> OperationResult {
        try await checkNoOperationInProgress(in: worktree)
        guard case .branch(let name) = try await headPosition(in: worktree) else {
            throw OperationError(String(localized: "Check out a branch before rebasing.", bundle: #bundle))
        }
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        // 途中にあるほかのブランチは動かさない。一緒に動くと、取り消しで戻しきれない
        return try await runRebase(["-c", "rebase.updateRefs=false", "rebase", "-q", "--autostash", onto],
                                   from: head, branch: "refs/heads/" + name, in: worktree)
    }

    /// 競合をすべて直したあとに続ける。メッセージは元のまま使う
    public func continueOperation(_ state: OperationState, in worktree: String) async throws -> OperationOutcome {
        switch state.kind {
        case .rebase, .fixup: return OperationOutcome(result: try await continueRebase(state, in: worktree))
        case .cherryPick: return try await resumePick(.cherryPick, skips: false, state, in: worktree)
        case .revert: return try await resumePick(.revert, skips: false, state, in: worktree)
        case .merge: throw OperationError(String(localized: "Commit the changes to finish the merge.", bundle: #bundle))
        }
    }

    /// 止まっているコミットを飛ばして続ける。直しかけの内容は消える
    public func skipOperation(_ state: OperationState, in worktree: String) async throws -> OperationOutcome {
        switch state.kind {
        case .rebase, .fixup: return OperationOutcome(result: try await skipRebase(state, in: worktree))
        case .cherryPick: return try await resumePick(.cherryPick, skips: true, state, in: worktree)
        case .revert: return try await resumePick(.revert, skips: true, state, in: worktree)
        case .merge: throw OperationError(String(localized: "Commit the changes to finish the merge.", bundle: #bundle))
        }
    }

    func continueRebase(_ state: OperationState, in worktree: String) async throws -> OperationResult {
        try await resume("--continue", state, check: {
            let status = try await status(in: worktree)
            guard status.conflictCount == 0 else {
                throw OperationError(String(localized: "Some files still have conflicts.", bundle: #bundle))
            }
            let unstaged = status.unstaged.filter { $0.kind != .untracked }.map(\.path)
            guard unstaged.isEmpty else {
                throw OperationError(String(localized: "These files have unstaged changes. Stage or discard them first.", bundle: #bundle) + "\n\n"
                    + unstaged.prefix(10).joined(separator: "\n") + (unstaged.count > 10 ? "\n…" : ""))
            }
        }, in: worktree)
    }

    func skipRebase(_ state: OperationState, in worktree: String) async throws -> OperationResult {
        try await resume("--skip", state, check: {}, in: worktree)
    }

    /// 画面で見たときと違うところで止まっていたら、何もしない（続けて 2 回押したときなど）
    private func resume(_ option: String, _ state: OperationState, check: () async throws -> Void, in worktree: String) async throws -> OperationResult {
        guard let directory = await rebaseDirectory(in: worktree), await rebaseState(in: worktree)?.isSamePlace(as: state) == true else {
            throw OperationError(String(localized: "The rebase has moved on. Check it again.", bundle: #bundle))
        }
        try await check()
        func read(_ name: String) -> String? {
            (try? String(contentsOfFile: directory + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // ほかのブランチも一緒に動かす設定で始めていたら、全部は戻せないので記録しない
        let movesOthers = read("update-refs")?.isEmpty == false
        var option = option
        // Fixup の途中なら、混ぜるところまでは自分で行う。git に任せると、元のメッセージが作業用の説明文に置き換わる
        if Self.exists(directory + "/message-fixup"), let head = read("amend"), try await line(["rev-parse", "HEAD"], in: worktree) == head {
            if option == "--skip" { _ = try await runner.run(["reset", "-q", "--hard"], in: worktree) }
            try await amendFixup(in: worktree)
            option = "--continue"
        }
        return try await runRebase(["rebase", option], from: movesOthers ? nil : read("orig-head"),
                                   branch: state.branch.map { "refs/heads/" + $0 },
                                   title: state.kind == .fixup ? String(localized: "Integrate Fixups", bundle: #bundle) : "Rebase", in: worktree)
    }

    func runRebase(_ arguments: [String], from: String?, branch: String?, title: String = "Rebase", in worktree: String) async throws -> OperationResult {
        let stash = try await stashes(in: worktree).first?.sha
        do {
            // メッセージの編集は求めない。scissors は、# で始まる行をコメントとして消さないため
            var arguments = arguments
            while true {
                do {
                    _ = try await runner.run(["-c", "core.editor=true", "-c", "commit.cleanup=scissors"] + arguments, in: worktree)
                    break
                } catch let error as GitError where error.stderr.contains("You asked to amend the most recent commit") {
                    // 混ぜたら変更が無くなったコミットで、git は止まる。続く Fixup が別のコミットに混ざらないよう、空のまま残して続ける
                    guard await isOperationInProgress(in: worktree), try await status(in: worktree).conflictCount == 0 else { throw error }
                    try await amendFixup(in: worktree)
                    arguments = ["rebase", "--continue"]
                }
            }
        } catch let error as GitError {
            // 競合ではない失敗（署名など）は、理由をそのまま伝える
            guard await isOperationInProgress(in: worktree), try await status(in: worktree).conflictCount > 0 else { throw error }
        }
        if await isOperationInProgress(in: worktree) { return .stopped }
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        let now = try? await line(["symbolic-ref", "-q", "HEAD"], in: worktree)
        var entry: UndoEntry?
        if let from, let branch, now == branch, from != head { entry = try rebaseEntry(title, from: from, to: head, branch: branch) }
        // 退避した変更を戻せなかったとき、git は成功として終わり、スタッシュに残す
        if try await stashes(in: worktree).first?.sha != stash, try await status(in: worktree).conflictCount > 0 { return .changesConflicted(entry) }
        return from == head ? .upToDate : .finished(entry)
    }

    /// ステージ済みの内容を、混ぜる先のコミットに入れる。Fixup だけなら、git が残した元のメッセージを使う
    private func amendFixup(in worktree: String) async throws {
        let file = (await rebaseDirectory(in: worktree) ?? "") + "/message-fixup"
        _ = try await runner.run(["commit", "-q", "--amend", "--allow-empty", "--no-verify", "--cleanup=verbatim"]
            + (Self.exists(file) ? ["-F", file] : ["--no-edit"]), in: worktree)
    }

    // MARK: 解決済みにする

    /// 競合の印が残っているファイル
    public func filesWithMarkers(_ files: [WorkingFile], in worktree: String) -> [String] {
        files.map(\.path).filter { path in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: worktree + "/" + path), options: .mappedIfSafe) else { return false }
            return ["<<<<<<< ", ">>>>>>> "].contains { data.starts(with: Data($0.utf8)) || data.range(of: Data(("\n" + $0).utf8)) != nil }
        }
    }

    /// 今の内容（消してあれば削除）をステージして、競合を終わらせる
    public func markResolved(_ files: [WorkingFile], in worktree: String) async throws -> UndoEntry? {
        let changes = files.compactMap(\.unstaged).filter { $0.kind == .conflicted }
        return try await recording(String(localized: "Mark as Resolved", bundle: #bundle), in: worktree) {
            try await updateIndex(["add", "-A"], changes, in: worktree)
        }
    }

    // MARK: 取り消し

    func rebaseEntry(_ title: String, from: String, to: String, branch: String) throws -> UndoEntry {
        func state(_ head: String) -> RepositoryState {
            RepositoryState(head: head, branch: branch, indexDigest: Data(), indexCopy: nil, files: [:])
        }
        return UndoEntry(title: title, message: nil, before: state(from), after: state(to), stash: nil,
                         isRebase: true, changesWorktree: false, backup: try BackupFolder())
    }

    /// ブランチの先端と、その間で変わったファイルだけを戻す。未コミットの変更はそのまま残し、重なるときは git が断る
    func applyRebase(_ entry: UndoEntry, _ direction: UndoDirection, orThrow changed: OperationError, in worktree: String) async throws {
        let (current, target) = direction == .undo ? (entry.after, entry.before) : (entry.before, entry.after)
        let now = try await currentState(in: worktree)
        guard let sha = target.head, now.head == current.head, now.branch == current.branch,
              await !isOperationInProgress(in: worktree) else { throw changed }
        do {
            _ = try await runner.run(["reset", "-q", "--keep", sha], in: worktree)
        } catch let error as GitError {
            guard ["not uptodate", "would be overwritten", "middle of a merge"].contains(where: error.stderr.contains) else { throw error }
            throw OperationError(String(localized: "Your uncommitted changes would be overwritten. Commit or stash them first.", bundle: #bundle))
        }
    }

    // MARK: やめる

    private func rebaseDirectory(in worktree: String) async -> String? {
        guard let gitDir = try? await line(["rev-parse", "--path-format=absolute", "--git-dir"], in: worktree) else { return nil }
        if Self.exists(gitDir + "/rebase-merge") { return gitDir + "/rebase-merge" }
        // rebase-apply は git am（パッチの取り込み）でも使われる
        let apply = gitDir + "/rebase-apply"
        return Self.exists(apply) && !Self.exists(apply + "/applying") ? apply : nil
    }

    /// 中止すると消える作業があるか。競合したときのまま、何も触っていなければ false。判断できないときは true
    public func abortLosesWork(_ kind: OperationState.Kind, in worktree: String) async -> Bool {
        guard [.rebase, .fixup].contains(kind) else { return await abortLosesPick(in: worktree) }
        guard let directory = await rebaseDirectory(in: worktree),
              let base = try? String(contentsOfFile: directory + "/onto", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              let original = try? String(contentsOfFile: directory + "/orig-head", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
              // 載せ直しが済んだコミットには、手で解決したものが含まれるかもしれない
              (try? await line(["rev-parse", "HEAD"], in: worktree)) == base,
              // AUTO_MERGE は、git が競合の印を書き込んだ直後の内容
              (try? await runner.run(["diff", "--quiet", "--no-ext-diff", "AUTO_MERGE", "--"], in: worktree)) != nil,
              let status = try? await status(in: worktree) else { return true }
        // 元のブランチにあるファイルと同じ名前の、新しいファイルは上書きされる
        let untracked = status.unstaged.filter { $0.kind == .untracked }.map(\.path)
        guard !untracked.isEmpty else { return false }
        guard let files = try? await runner.run(["ls-tree", "-r", "-z", "--name-only", original], in: worktree) else { return true }
        return !Set(Parsers.fields(files, separator: 0)).isDisjoint(with: untracked)
    }

    /// 始める前に戻す。Rebase で退避していた未コミットの変更も、git が戻す
    public func abortOperation(_ kind: OperationState.Kind, in worktree: String) async throws {
        let command = switch kind {
        case .rebase, .fixup: "rebase"
        case .merge: "merge"
        case .cherryPick: "cherry-pick"
        case .revert: "revert"
        }
        _ = try await runner.run([command, "--abort"], in: worktree)
    }
}
