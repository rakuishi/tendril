import Foundation

/// 今チェックアウトしているもの
enum HeadPosition: Equatable, Sendable {
    /// refs/heads/ を除いた名前
    case branch(String)
    case detached(String)
}

/// 作り直せるように控えた、手元のブランチ
struct BranchRecord: Equatable, Sendable {
    let name: String
    let sha: String
    /// 上流など、git config の branch.<name>.* 。値を複数持つキーもあるので配列にする
    let config: [ConfigEntry]

    struct ConfigEntry: Equatable, Sendable {
        let key: String, value: String
    }
}

/// 作り直せるように控えた Worktree
struct WorktreeRecord: Equatable, Sendable {
    let path: String
    let head: HeadPosition
}

/// ブランチと Worktree の変更。まとめて行ったものは、まとめて取り消す
struct RefChange: Sendable {
    var head: (from: HeadPosition, to: HeadPosition)?
    var branch: (record: BranchRecord, isAdded: Bool)?
    var worktree: (record: WorktreeRecord, isAdded: Bool)?
    /// 上流の変更。ほかの変更とは一緒に行わない
    var upstream: (branch: String, from: [BranchRecord.ConfigEntry], to: [BranchRecord.ConfigEntry])?
    /// ブランチ名の変更。ほかの変更とは一緒に行わない
    var rename: (from: String, to: String)?
}

/// 新しいブランチの始点
public enum BranchStart: Equatable, Sendable {
    /// 手元のブランチの正式名（refs/heads/...）
    case local(String)
    /// リモートのブランチの正式名（refs/remotes/...）。上流に設定する
    case remote(String)
    case commit(String)

    var revision: String {
        switch self {
        case .local(let name), .remote(let name), .commit(let name): name
        }
    }
    var trackOption: String { if case .remote = self { "--track" } else { "--no-track" } }
}

/// リモートのブランチを手元に持ってくるときに、すること
public enum RemoteCheckout: Equatable, Sendable {
    case create(name: String)
    /// すでに手元にあり、つながっている
    case existing(Branch)
    /// 同じ名前のブランチがあるが、つながっていない
    case unrelated(name: String)
}

extension RefSnapshot {
    public func checkout(ofRemote branch: Branch) -> RemoteCheckout {
        let name = Self.localName(ofRemote: branch.name)
        guard let local = locals.first(where: { $0.name == name }) else { return .create(name: name) }
        return local.upstream == branch.name ? .existing(local) : .unrelated(name: name)
    }

    /// origin/feat/x → feat/x
    public static func localName(ofRemote name: String) -> String {
        name.firstIndex(of: "/").map { String(name[name.index(after: $0)...]) } ?? name
    }
}

/// ブランチ名として使えない理由
public enum BranchNameProblem: Equatable, Sendable {
    case invalid
    case exists
    /// feat があると、feat/x は作れない（逆も同じ）
    case overlaps(String)

    /// git check-ref-format と同じ決まり。入力のたびに調べるので、git は呼ばない
    public static func find(in name: String, existing: [String]) -> BranchNameProblem? {
        let forbidden: Set<Unicode.Scalar> = [" ", "~", "^", ":", "?", "*", "[", "\\"]
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        if name.isEmpty || name == "@" || name == "HEAD" || name.hasPrefix("-") || name.hasSuffix(".")
            || name.contains("..") || name.contains("@{")
            || name.unicodeScalars.contains(where: { forbidden.contains($0) || $0.value < 0x20 || $0.value == 0x7f })
            || parts.contains(where: { $0.isEmpty || $0.hasPrefix(".") || $0.hasSuffix(".lock") }) { return .invalid }
        // Mac のファイルシステムは大文字と小文字を区別しないので、git も同じ名前として扱うことがある
        let lower = name.lowercased()
        for other in existing {
            let otherLower = other.lowercased()
            if otherLower == lower { return .exists }
            if otherLower.hasPrefix(lower + "/") || lower.hasPrefix(otherLower + "/") { return .overlaps(other) }
        }
        return nil
    }
}

extension GitClient {
    // MARK: 切り替え

    /// 未コミットの変更は、git が安全に持ち越せるときだけ持ち越す。断られたら何も変えない
    public func switchBranch(to name: String, in worktree: String) async throws -> UndoEntry? {
        let from = try await headPosition(in: worktree)
        guard from != .branch(name) else { return nil }
        try await switchHead(to: .branch(name), in: worktree)
        // まだコミットが無いところには戻れない
        guard let from else { return nil }
        return try refEntry(String(localized: "Switch Branch", bundle: #bundle), RefChange(head: (from, .branch(name))))
    }

    /// まだコミットが無ければ nil
    func headPosition(in worktree: String) async throws -> HeadPosition? {
        guard let sha = try? await line(["rev-parse", "-q", "--verify", "HEAD"], in: worktree) else { return nil }
        guard let ref = try? await line(["symbolic-ref", "-q", "HEAD"], in: worktree), ref.hasPrefix("refs/heads/") else { return .detached(sha) }
        return .branch(String(ref.dropFirst(11)))
    }

    private func switchHead(to target: HeadPosition, in worktree: String) async throws {
        let arguments = switch target {
        case .branch(let name): ["--no-guess", name]
        case .detached(let sha): ["--detach", sha]
        }
        try await runSwitch(arguments, to: target, in: worktree)
    }

    private func runSwitch(_ arguments: [String], to target: HeadPosition, in worktree: String) async throws {
        try await checkNoOperationInProgress(in: worktree)
        do {
            _ = try await runner.run(["switch", "-q"] + arguments, in: worktree)
        } catch let error as GitError {
            // post-checkout フックが失敗すると、切り替えは済んでいても git は失敗を返す
            if (try? await headPosition(in: worktree)) == target { return }
            throw Self.blockedByChanges(error) ?? error
        }
    }

    /// 未コミットの変更が上書きされるために断られたのなら、そのファイルを添えて説明する
    static func blockedByChanges(_ error: GitError) -> OperationError? {
        guard error.stderr.contains("would be overwritten by checkout") || error.stderr.contains("would be removed by checkout")
            || error.stderr.contains("would be overwritten by merge") || error.stderr.contains("would lose untracked files") else { return nil }
        let files = error.stderr.split(separator: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
        let list = files.prefix(10).joined(separator: "\n") + (files.count > 10 ? "\n…" : "")
        return OperationError(String(localized: "These files have uncommitted changes that would be overwritten. Commit or stash them first.", bundle: #bundle) + "\n\n" + list)
    }

    // MARK: 作成

    public func createBranch(_ name: String, from start: BranchStart, switching: Bool, in worktree: String) async throws -> UndoEntry? {
        try await checkName(name, in: worktree)
        var change = RefChange()
        if switching {
            let from = try await headPosition(in: worktree)
            // 断られたときは、ブランチも作られない
            try await runSwitch(["-c", name, start.trackOption, start.revision], to: .branch(name), in: worktree)
            if let from { change.head = (from, .branch(name)) }
        } else {
            try await makeBranch(name, from: start, in: worktree)
        }
        guard let record = try await branchRecord(name, in: worktree) else { return nil }
        change.branch = (record, true)
        // 戻る先が無ければ、使っているブランチは消せない
        if switching, change.head == nil { return nil }
        return try refEntry(String(localized: "Create Branch", bundle: #bundle), change)
    }

    private func makeBranch(_ name: String, from start: BranchStart, in worktree: String) async throws {
        _ = try await runner.run(["branch", "-q", start.trackOption, name, start.revision], in: worktree)
    }

    private func checkName(_ name: String, in worktree: String) async throws {
        guard !name.hasPrefix("-"), (try? await runner.run(["check-ref-format", "refs/heads/" + name], in: worktree)) != nil else {
            throw OperationError(String(localized: "“\(name)” can’t be used as a branch name.", bundle: #bundle))
        }
    }

    // MARK: 削除

    /// 上流か、今いる場所のコミットに含まれているか（git branch -d と同じ基準）。含まれていなければ、消すと失われるコミットがある
    public func isMerged(_ branch: Branch, in worktree: String) async -> Bool {
        var bases = ["HEAD"]
        if !branch.isUpstreamGone, let upstream = try? await line(["for-each-ref", "--format=%(upstream)", branch.refName], in: worktree),
           !upstream.isEmpty { bases.append(upstream) }
        for base in bases where (try? await runner.run(["merge-base", "--is-ancestor", branch.refName, base], in: worktree)) != nil { return true }
        return false
    }

    /// マージ済みかどうかは調べずに消す。先に isMerged で確かめる。画面で見たときから動いていたら消さない
    public func deleteBranch(_ branch: Branch, in worktree: String) async throws -> UndoEntry? {
        guard let record = try await branchRecord(branch.name, in: worktree), record.sha == branch.sha else {
            throw OperationError(String(localized: "“\(branch.name)” has changed. Check it again before deleting.", bundle: #bundle))
        }
        try await removeBranch(record, in: worktree)
        return try refEntry(String(localized: "Delete Branch", bundle: #bundle), RefChange(branch: (record, false)))
    }

    private func removeBranch(_ record: BranchRecord, in worktree: String) async throws {
        _ = try await runner.run(["branch", "-q", "-D", record.name], in: worktree)
    }

    func branchRecord(_ name: String, in worktree: String) async throws -> BranchRecord? {
        guard let sha = try? await line(["rev-parse", "-q", "--verify", "refs/heads/" + name], in: worktree) else { return nil }
        let prefix = "branch." + name + "."
        let config = Parsers.fields(try await runner.run(["config", "--local", "--list", "-z"], in: worktree)).compactMap { field -> BranchRecord.ConfigEntry? in
            let pair = field.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            // branch.a.b.remote は、a ではなく a.b の設定
            guard pair.count == 2, pair[0].hasPrefix(prefix), !pair[0].dropFirst(prefix.count).contains(".") else { return nil }
            return BranchRecord.ConfigEntry(key: pair[0], value: pair[1])
        }
        return BranchRecord(name: name, sha: sha, config: config)
    }

    private func restoreBranch(_ record: BranchRecord, in worktree: String) async throws {
        // 空文字は「まだ無いこと」の指定
        _ = try await runner.run(["update-ref", "-m", "tendril: undo/redo", "refs/heads/" + record.name, record.sha, ""], in: worktree)
        try await replaceConfig([], with: record.config, in: worktree)
    }

    // MARK: 名前の変更

    /// 手元の名前だけを変える。上流などの設定と、使っている Worktree は、git が新しい名前に付け替える
    public func renameBranch(_ branch: Branch, to name: String, in worktree: String) async throws -> UndoEntry? {
        guard name != branch.name else { return nil }
        try await checkName(name, in: worktree)
        try await moveBranch(from: branch.name, to: name, in: worktree)
        return try refEntry(String(localized: "Rename Branch", bundle: #bundle), RefChange(rename: (branch.name, name)))
    }

    private func moveBranch(from: String, to: String, in worktree: String) async throws {
        // 大文字と小文字だけの違いは、Mac では「もうある」とみなされるので、上書きの指定が要る
        let option = from.lowercased() == to.lowercased() ? "-M" : "-m"
        do {
            _ = try await runner.run(["branch", option, from, to], in: worktree)
        } catch let error as GitError where error.stderr.contains("is being rebased") || error.stderr.contains("is being bisected") {
            throw OperationError(String(localized: "“\(from)” is in the middle of a rebase or bisect. Finish it first.", bundle: #bundle))
        }
    }

    /// rev-parse は、Mac では大文字と小文字の違う名前も見つけてしまうので、一覧から探す
    private func hasLocalBranch(_ name: String, in worktree: String) async throws -> Bool {
        let refs = try await runner.run(["for-each-ref", "--format=%(refname)", "refs/heads/" + name], in: worktree)
        return Parsers.fields(refs, separator: UInt8(ascii: "\n")).contains("refs/heads/" + name)
    }

    // MARK: 上流

    /// 手元のブランチの上流を変える。upstream はリモートのブランチの正式名（refs/remotes/...）で、nil なら外す
    public func setUpstream(of branch: Branch, to upstream: String?, in worktree: String) async throws -> UndoEntry? {
        let from = try await upstreamConfig(of: branch.name, in: worktree)
        if let upstream {
            _ = try await runner.run(["branch", "-q", "--set-upstream-to=" + upstream, branch.name], in: worktree)
        } else {
            guard !from.isEmpty else { return nil }
            _ = try await runner.run(["branch", "--unset-upstream", branch.name], in: worktree)
        }
        let to = try await upstreamConfig(of: branch.name, in: worktree)
        guard from != to else { return nil }
        return try refEntry(String(localized: "Change Upstream", bundle: #bundle), RefChange(upstream: (branch.name, from, to)))
    }

    /// 上流を変えると git が書き換える設定。rebase は branch.autoSetupRebase があると加わる
    private func upstreamConfig(of name: String, in worktree: String) async throws -> [BranchRecord.ConfigEntry] {
        let keys = ["remote", "merge", "rebase"].map { "branch." + name + "." + $0 }
        return try await branchRecord(name, in: worktree)?.config.filter { keys.contains($0.key) } ?? []
    }

    private func replaceConfig(_ current: [BranchRecord.ConfigEntry], with target: [BranchRecord.ConfigEntry], in worktree: String) async throws {
        for key in Set(current.map(\.key)) { _ = try await runner.run(["config", "--local", "--unset-all", key], in: worktree) }
        for entry in target { _ = try await runner.run(["config", "--local", "--add", entry.key, entry.value], in: worktree) }
    }

    // MARK: 取り消し

    func refEntry(_ title: String, _ change: RefChange) throws -> UndoEntry {
        let empty = RepositoryState(head: nil, branch: nil, indexDigest: Data(), indexCopy: nil, files: [:])
        return UndoEntry(title: title, message: nil, before: empty, after: empty, stash: nil, refs: change,
                         changesWorktree: false, backup: try BackupFolder())
    }

    /// 記録したときのままかを先にすべて確かめ、それから「作る → 移る → 消す」の順に行う
    func apply(_ change: RefChange, _ direction: UndoDirection, orThrow changed: OperationError, in worktree: String) async throws {
        let isRedo = direction == .redo
        if let (branch, from, to) = change.upstream {
            let (current, target) = isRedo ? (from, to) : (to, from)
            guard try await branchRecord(branch, in: worktree) != nil,
                  try await upstreamConfig(of: branch, in: worktree) == current else { throw changed }
            return try await replaceConfig(current, with: target, in: worktree)
        }
        if let (old, new) = change.rename {
            let (current, target) = isRedo ? (old, new) : (new, old)
            guard try await hasLocalBranch(current, in: worktree), try await !hasLocalBranch(target, in: worktree) else { throw changed }
            return try await moveBranch(from: current, to: target, in: worktree)
        }
        let adds = (branch: change.branch.map { $0.isAdded == isRedo }, worktree: change.worktree.map { $0.isAdded == isRedo })
        if let record = change.branch?.record, let adds = adds.branch {
            let now = try? await line(["rev-parse", "-q", "--verify", "refs/heads/" + record.name], in: worktree)
            guard now == (adds ? nil : record.sha) else { throw changed }
        }
        if let head = change.head {
            guard try await headPosition(in: worktree) == (isRedo ? head.from : head.to) else { throw changed }
        }
        if let record = change.worktree?.record, let adds = adds.worktree {
            if adds {
                guard !Self.exists(record.path) else { throw changed }
            } else {
                try await checkRemovable(record, orThrow: changed, in: worktree)
            }
        }

        if let record = change.branch?.record, adds.branch == true { try await restoreBranch(record, in: worktree) }
        do {
            if let head = change.head { try await switchHead(to: isRedo ? head.to : head.from, in: worktree) }
            if let record = change.worktree?.record, adds.worktree == true { try await addWorktree(record, in: worktree) }
        } catch {
            // 続きができなかったのなら、作り直したブランチを残さない
            if let record = change.branch?.record, adds.branch == true { try? await removeBranch(record, in: worktree) }
            throw error
        }
        if let record = change.worktree?.record, adds.worktree == false { try await removeWorktree(record.path, force: false, in: worktree) }
        if let record = change.branch?.record, adds.branch == false { try await removeBranch(record, in: worktree) }
    }
}
