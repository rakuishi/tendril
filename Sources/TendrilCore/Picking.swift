import Foundation

/// 選んだコミットを、今のブランチに入れる操作
public enum PickAction: Sendable {
    /// 同じ変更のコミットを作る
    case cherryPick
    /// 変更を打ち消すコミットを作る
    case revert

    var command: String { self == .cherryPick ? "cherry-pick" : "revert" }
    var title: String { self == .cherryPick ? "Cherry-pick" : "Revert" }
    /// 途中で止まっているコミットの記録
    var headFile: String { self == .cherryPick ? "CHERRY_PICK_HEAD" : "REVERT_HEAD" }
}

/// 途中で止まる操作の結果
public struct OperationOutcome: Sendable {
    public let result: OperationResult
    /// 変更がすでに入っていて（またはもう無くて）、飛ばしたコミットの数
    public var skipped = 0

    public init(result: OperationResult, skipped: Int = 0) {
        self.result = result
        self.skipped = skipped
    }
}

extension GitClient {
    // MARK: 途中の状態

    /// Rebase 以外の、途中で止まっている操作。状態を読むたびに調べるので、git はなるべく呼ばない
    func pausedOperation(branch: String?, in worktree: String) async -> OperationState? {
        guard let gitDir = Self.gitDirectory(of: worktree) else { return nil }
        func read(_ name: String) -> String? {
            (try? String(contentsOfFile: gitDir + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func subject(_ sha: String) async -> String? { try? await line(["log", "-1", "--no-show-signature", "--format=%s", sha, "--"], in: worktree) }

        if let merged = read("MERGE_HEAD")?.split(separator: "\n").first.map(String.init) {
            let name = try? await line(["for-each-ref", "--count=1", "--points-at", merged, "--format=%(refname:short)", "refs/heads", "refs/remotes"], in: worktree)
            var state = OperationState(branch: branch, step: 0, total: 0, onto: name.flatMap { $0.isEmpty ? nil : $0 } ?? String(merged.prefix(7)),
                                       resolved: await resolvedCount(in: worktree), kind: .merge)
            state.message = Self.preparedMessage(in: gitDir)
            return state
        }
        // 複数のコミットのうち、残っているもの。止まっているコミットを含む
        var todo = read("sequencer/todo")?.split(separator: "\n").filter { !$0.hasPrefix("#") } ?? []
        // ターミナルでコミットしたあとは、済んだものが先頭に残っている
        if read("CHERRY_PICK_HEAD") == nil, read("REVERT_HEAD") == nil, todo.count > 1, let last = read("sequencer/abort-safety"),
           let head = try? await line(["rev-parse", "HEAD"], in: worktree), head != last { todo.removeFirst() }
        let action: PickAction
        if read("CHERRY_PICK_HEAD") != nil { action = .cherryPick }
        else if read("REVERT_HEAD") != nil { action = .revert }
        else if let first = todo.first { action = first.hasPrefix("revert") ? .revert : .cherryPick }
        else { return nil }
        var done = 0
        if let start = read("sequencer/head"), let count = try? await line(["rev-list", "--count", start + "..HEAD", "--"], in: worktree) { done = Int(count) ?? 0 }
        let current = read(action.headFile) ?? todo.first?.split(separator: " ").dropFirst().first.map(String.init)
        var name: String?
        if let current { name = await subject(current) }
        return OperationState(branch: branch, step: done + 1, total: done + max(todo.count, 1), subject: name,
                              resolved: await resolvedCount(in: worktree), kind: action == .cherryPick ? .cherryPick : .revert)
    }

    /// .git は、Worktree では場所を書いたファイルになっている
    static func gitDirectory(of worktree: String) -> String? {
        let path = worktree + "/.git"
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return path }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8), text.hasPrefix("gitdir: ") else { return nil }
        let target = text.dropFirst(8).trimmingCharacters(in: .newlines)
        return target.hasPrefix("/") ? target : worktree + "/" + target
    }

    /// git が用意したメッセージ。競合したときに付く、ファイルの一覧は除く
    static func preparedMessage(in gitDir: String) -> String? {
        guard var text = try? String(contentsOfFile: gitDir + "/MERGE_MSG", encoding: .utf8) else { return nil }
        if let range = text.range(of: "\n# Conflicts:\n", options: .backwards) {
            text = String(text[..<range.lowerBound])
            // commit.cleanup が scissors のときは、切り取り線も付く
            if let line = text.range(of: "\n# ------------------------ >8 ------------------------\n", options: .backwards),
               text[line.upperBound...].split(separator: "\n").allSatisfy({ $0.hasPrefix("#") }) { text = String(text[..<line.lowerBound]) }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    // MARK: 始める

    /// commits は、履歴に出ている順（新しいものが先）で渡す
    public func pick(_ commits: [Commit], _ action: PickAction, in worktree: String) async throws -> OperationOutcome {
        try await checkNoOperationInProgress(in: worktree)
        guard case .branch(let name) = try await headPosition(in: worktree) else {
            throw OperationError(String(localized: "Check out a branch first.", bundle: #bundle))
        }
        // git も断るが、複数のコミットでは途中の状態が残り、それを中止するとステージ済みの変更が消える
        guard await isIndexClean(in: worktree) else {
            throw OperationError(String(localized: "You have staged changes. Commit or stash them first.", bundle: #bundle))
        }
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        let shas = (action == .cherryPick ? commits.reversed() : commits).map(\.sha)
        do {
            return try await runPick(action, (action == .revert ? ["--no-edit"] : []) + shas, from: head, branch: "refs/heads/" + name, in: worktree)
        } catch {
            // 競合ではない理由で途中まで進んだのなら、始める前に戻す
            if await isOperationInProgress(in: worktree) { _ = try? await runner.run([action.command, "--abort"], in: worktree) }
            throw (error as? GitError).flatMap(Self.blockedByChanges) ?? error
        }
    }

    private func isIndexClean(in worktree: String) async -> Bool {
        (try? await runner.run(["diff", "--cached", "--quiet", "--no-ext-diff"], in: worktree)) != nil
    }

    /// 空になるコミットでは git が止まるので、飛ばして続ける
    private func runPick(_ action: PickAction, _ arguments: [String], from: String, branch: String?, skipped: Int = 0, in worktree: String) async throws -> OperationOutcome {
        var arguments = arguments, skipped = skipped
        run: while true {
            do {
                _ = try await runner.run(["-c", "core.editor=true", "-c", "commit.cleanup=whitespace", action.command] + arguments, in: worktree)
                break
            } catch let error as GitError {
                let isPaused = await isOperationInProgress(in: worktree)
                if isPaused, try await status(in: worktree).conflictCount > 0 { return OperationOutcome(result: .stopped, skipped: skipped) }
                guard await isIndexClean(in: worktree) else { throw error }
                if hasPickHead(action, in: worktree) {
                    arguments = ["--skip"]
                } else if action == .revert, error.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    // 打ち消すものがもう無い。Revert では、止まったコミットの記録も理由も残らない
                    if !isPaused { skipped += 1; break run }
                    arguments = ["--continue"]
                } else { throw error }
                skipped += 1
            }
        }
        return OperationOutcome(result: try await finishPick(action, from: from, branch: branch, in: worktree), skipped: skipped)
    }

    private func finishPick(_ action: PickAction, from: String, branch: String?, in worktree: String) async throws -> OperationResult {
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        guard head != from else { return .upToDate }
        let now = try? await line(["symbolic-ref", "-q", "HEAD"], in: worktree)
        guard let branch, branch == now else { return .finished(nil) }
        return .finished(try rebaseEntry(action.title, from: from, to: head, branch: branch))
    }

    private func hasPickHead(_ action: PickAction, in worktree: String) -> Bool {
        Self.gitDirectory(of: worktree).map { Self.exists($0 + "/" + action.headFile) } ?? false
    }

    // MARK: 続ける

    func resumePick(_ action: PickAction, skips: Bool, _ state: OperationState, in worktree: String) async throws -> OperationOutcome {
        guard let gitDir = Self.gitDirectory(of: worktree), try await status(in: worktree).operation?.isSamePlace(as: state) == true else {
            throw OperationError(String(localized: "The state has changed. Check it again.", bundle: #bundle))
        }
        let start = try? String(contentsOfFile: gitDir + "/sequencer/head", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        let from = start ?? head, branch = state.branch.map { "refs/heads/" + $0 }
        guard hasPickHead(action, in: worktree) else {
            // ターミナルでコミットしたあと。飛ばすものはもう無い
            if skips { throw OperationError(String(localized: "This commit is already done. Click Continue.", bundle: #bundle)) }
            return try await runPick(action, ["--continue"], from: from, branch: branch, in: worktree)
        }
        if skips { return try await runPick(action, ["--skip"], from: from, branch: branch, in: worktree) }
        guard try await status(in: worktree).conflictCount == 0 else {
            throw OperationError(String(localized: "Some files still have conflicts.", bundle: #bundle))
        }
        // 直したら変更が無くなった
        if await isIndexClean(in: worktree) { return try await runPick(action, ["--skip"], from: from, branch: branch, skipped: 1, in: worktree) }
        // --continue に任せると、メッセージの # で始まる行が消えるので、自分でコミットする
        var message = Self.preparedMessage(in: gitDir)
        if message == nil { message = try await line(["log", "-1", "--no-show-signature", "--format=%B", action.headFile, "--"], in: worktree) }
        _ = try await runner.run(["commit", "-q", "--cleanup=whitespace", "-F", "-"], input: Data((message ?? "").utf8), in: worktree)
        if await isOperationInProgress(in: worktree) {
            return try await runPick(action, ["--continue"], from: from, branch: branch, in: worktree)
        }
        return OperationOutcome(result: try await finishPick(action, from: from, branch: branch, in: worktree))
    }

    // MARK: やめる

    /// 中止すると消える作業があるか。競合したときのまま、何も触っていなければ false。判断できないときは true
    func abortLosesPick(in worktree: String) async -> Bool {
        guard let gitDir = Self.gitDirectory(of: worktree), let head = try? await line(["rev-parse", "HEAD"], in: worktree) else { return true }
        // 済んだコミットには、手で解決したものが含まれるかもしれない
        if let start = try? String(contentsOfFile: gitDir + "/sequencer/head", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), start != head { return true }
        return (try? await runner.run(["diff", "--quiet", "--no-ext-diff", "AUTO_MERGE", "--"], in: worktree)) == nil
    }
}
