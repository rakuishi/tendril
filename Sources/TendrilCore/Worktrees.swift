import Foundation

/// Worktree を消す前に確かめたこと
public struct WorktreeRemovalCheck: Equatable, Sendable {
    /// 未コミットの変更があるファイルの数
    public let changes: Int
    /// Rebase などの途中
    public let isInterrupted: Bool
    /// どのブランチにも含まれないコミットがある
    public let hasLooseCommits: Bool
    /// 一緒に消しても失われるコミットが無いブランチ
    public let mergedBranch: Branch?

    /// 消すと取り戻せないものがあるか
    public var losesWork: Bool { changes > 0 || isInterrupted || hasLooseCommits }
}

extension GitClient {
    // MARK: 場所

    /// 作る場所。base が空なら、リポジトリの隣の <repo>.worktrees 。指定があれば、その下の <repo>
    public static func worktreePath(for branch: String, of repository: Repository, base: String) -> String {
        // git は実際のパスで記録するので、リンクはたどっておく
        let base = realpath(base, nil).map { pointer in defer { free(pointer) }; return String(cString: pointer) } ?? base
        let folder = base.isEmpty ? repository.path + ".worktrees" : base + "/" + repository.name
        let name = branch.replacingOccurrences(of: "/", with: "-")
        // フォルダが消えていても、git の一覧に残っている場所には作れない
        let registered = Set(repository.worktrees.map(\.path))
        func isFree(_ path: String) -> Bool { !exists(path) && !registered.contains(path) }
        let first = folder + "/" + name
        if isFree(first) { return first }
        return (2...).lazy.map { first + "-\($0)" }.first(where: isFree)!
    }

    // MARK: 作成

    /// 手元にあるブランチで Worktree を作る
    public func createWorktree(at path: String, branch: String, in worktree: String) async throws -> UndoEntry {
        let record = WorktreeRecord(path: path, head: .branch(branch))
        try await addWorktree(record, in: worktree)
        return try refEntry(String(localized: "Create Worktree", bundle: #bundle), RefChange(worktree: (record, true)))
    }

    /// ブランチも新しく作る。Worktree を作れなければ、ブランチも残さない
    public func createWorktree(at path: String, newBranch name: String, from start: BranchStart, in worktree: String) async throws -> UndoEntry {
        let created = try await createBranch(name, from: start, switching: false, in: worktree)
        do {
            var entry = try await createWorktree(at: path, branch: name, in: worktree)
            entry.refs?.branch = created?.refs?.branch
            return entry
        } catch {
            if let branch = created?.refs?.branch?.record { _ = try? await runner.run(["branch", "-q", "-D", branch.name], in: worktree) }
            throw error
        }
    }

    func addWorktree(_ record: WorktreeRecord, in worktree: String) async throws {
        let target = switch record.head {
        case .branch(let name): [record.path, name]
        case .detached(let sha): ["--detach", record.path, sha]
        }
        do {
            _ = try await runner.run(["worktree", "add", "-q"] + target, in: worktree)
        } catch let error as GitError {
            // post-checkout フックが失敗すると、作成は済んでいても git は失敗を返す
            guard try await worktrees(in: worktree).contains(where: { $0.path == record.path && !$0.isMissing }),
                  (try? await headPosition(in: record.path)) == record.head else { throw error }
        }
    }

    private func worktrees(in worktree: String) async throws -> [Worktree] {
        Parsers.worktrees(try await runner.run(["worktree", "list", "--porcelain", "-z"], in: worktree))
    }

    // MARK: 削除

    /// host は、残るほうの作業場所。ブランチがマージ済みかどうかは、そこを基準にする
    public func checkRemoval(of tree: Worktree, in host: String) async throws -> WorktreeRemovalCheck {
        let status = try await status(in: tree.path)
        var merged: Branch?, isLoose = false
        if let name = tree.branch, let branch = try await refs(in: host).locals.first(where: { $0.name == name }) {
            if await isMerged(branch, in: host) { merged = branch }
        } else if tree.branch == nil, let head = status.head {
            let found = try await runner.run(["for-each-ref", "--count=1", "--contains", head, "--format=x", "refs/heads", "refs/remotes", "refs/tags"], in: host)
            isLoose = found.isEmpty
        }
        return WorktreeRemovalCheck(changes: status.changedFileCount, isInterrupted: await isOperationInProgress(in: tree.path),
                                    hasLooseCommits: isLoose, mergedBranch: merged)
    }

    /// force は、未コミットの変更が消えることを確認したときだけ。branch を渡すと、そのブランチも消す
    public func deleteWorktree(_ tree: Worktree, force: Bool, branch: Branch? = nil, in host: String) async throws -> UndoEntry? {
        let head = try await headPosition(in: tree.path)
        try await removeWorktree(tree.path, force: force, in: host)
        guard let head else { return nil }
        var change = RefChange(worktree: (WorktreeRecord(path: tree.path, head: head), false))
        // ブランチだけ消せなかったときも、Worktree は消えている。取り消せるように、記録は必ず返す
        if let branch, let deleted = try? await deleteBranch(branch, in: host) { change.branch = deleted.refs?.branch }
        return try refEntry(String(localized: "Delete Worktree", bundle: #bundle), change)
    }

    /// フォルダが消えた Worktree を、git の一覧から外す（git worktree prune と違い、この 1 つだけ）
    public func forgetWorktree(_ tree: Worktree, in host: String) async throws {
        // 調べたあとに、外したディスクなどが戻っていたら消さない
        guard !Self.exists(tree.path) else {
            throw OperationError(String(localized: "The folder is back, so nothing was removed.", bundle: #bundle))
        }
        _ = try await runner.run(["worktree", "remove", tree.path], in: host)
    }

    func removeWorktree(_ path: String, force: Bool, in host: String) async throws {
        _ = try await runner.run(["worktree", "remove"] + (force ? ["--force"] : []) + [path], in: host)
        // Tendril が作った置き場所が空になったら片付ける。rmdir は空のときだけ成功する
        let parent = (path as NSString).deletingLastPathComponent
        if parent.hasSuffix(".worktrees") { rmdir(parent) }
    }

    /// 取り消しで消してよいのは、作ったときのまま何も置かれていない Worktree だけ。git が無視するファイルも、消えると戻せない
    func checkRemovable(_ record: WorktreeRecord, orThrow changed: OperationError, in worktree: String) async throws {
        guard try await worktrees(in: worktree).contains(where: { $0.path == record.path && !$0.isMissing }),
              try await headPosition(in: record.path) == record.head, await !isOperationInProgress(in: record.path) else { throw changed }
        let files = try await runner.run(["status", "--porcelain", "-z", "--ignored", "--untracked-files=all"], in: record.path)
        guard files.isEmpty else {
            let name = (record.path as NSString).lastPathComponent
            throw OperationError(String(localized: "The Worktree “\(name)” has files that would be lost. To delete it anyway, right-click it in the list.", bundle: #bundle))
        }
    }
}
