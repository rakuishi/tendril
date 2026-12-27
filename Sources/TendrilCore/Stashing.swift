import Foundation

/// 操作で増えた、または減ったスタッシュ
struct StashChange: Sendable {
    let stash: Stash
    let isAdded: Bool
}

/// スタッシュの操作。スタッシュは番号が変わりやすいので、いつも SHA で見分ける
extension GitClient {
    /// 新しいファイルも含めて、すべての変更を保存する
    public func stashChanges(message: String, in worktree: String) async throws -> UndoEntry? {
        // マージなどの途中の状態は、スタッシュすると消えて元に戻せない
        if await isOperationInProgress(in: worktree) {
            throw OperationError(String(localized: "A merge or rebase is in progress. Finish it first.", bundle: #bundle))
        }
        let files = try await status(in: worktree).files
        // 中にある別のリポジトリ（サブモジュールなど）は、git stash の対象にならない
        let paths = Set(files.flatMap(\.changes).flatMap { [$0.oldPath, $0.path].compactMap { $0 } })
            .filter { !$0.hasSuffix("/") && !Self.isDirectory(worktree + "/" + $0) }
        let message = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await recordingStash("Stash", paths: paths, in: worktree) {
            let previous = try await stashes(in: worktree).first
            // ファイル名の記号を無効にする設定のままだと、git が新しいファイルを片付けられずに残してしまう
            _ = try await runner.run(["--no-literal-pathspecs", "stash", "push", "-q", "--include-untracked"]
                + (message.isEmpty ? [] : ["-m", message]), in: worktree)
            guard let new = try await stashes(in: worktree).first, new.sha != previous?.sha else {
                throw OperationError(String(localized: "There are no changes to stash.", bundle: #bundle))
            }
            return StashChange(stash: new, isAdded: true)
        }
    }

    /// スタッシュの変更を作業ツリーに戻す。スタッシュは残る。
    /// 競合などで戻しきれないときは、始める前の状態に戻してから失敗する。
    public func applyStash(_ stash: Stash, in worktree: String) async throws -> UndoEntry? {
        let paths = try await paths(changedBy: stash, in: worktree)
        for path in paths { try Self.checkReplaceable(path, in: worktree) }

        func attempt(_ options: [String]) async throws -> UndoEntry? {
            try await recording("Apply Stash", paths: paths, in: worktree) {
                do {
                    // フォルダごとの名前変更を推測させない（書き換わるファイルを先に知るため）
                    _ = try await runner.run(["--no-literal-pathspecs", "-c", "merge.directoryRenames=false",
                                              "stash", "apply", "-q"] + options + [stash.sha], in: worktree)
                } catch let error as GitError {
                    let conflicts = try await status(in: worktree).unstaged.filter { $0.kind == .conflicted }.map(\.path)
                    guard !conflicts.isEmpty else { throw error }
                    throw OperationError(String(localized: "These files conflict:", bundle: #bundle) + "\n"
                        + conflicts.prefix(10).joined(separator: "\n") + (conflicts.count > 10 ? "\n…" : ""))
                }
            }
        }
        // ステージの状態も戻す。そこだけが今の内容と合わないなら、変更だけを戻す
        do { return try await attempt(["--index"]) } catch is CancellationError { throw CancellationError() } catch {
            return try await attempt([])
        }
    }

    public func dropStash(_ stash: Stash, in worktree: String) async throws -> UndoEntry? {
        try await recordingStash("Drop Stash", in: worktree) {
            try await dropStash(sha: stash.sha, in: worktree)
            return StashChange(stash: stash, isAdded: false)
        }
    }

    // MARK: 一覧の出し入れ（取り消しでも使う）

    func hasStash(_ stash: Stash, in worktree: String) async throws -> Bool {
        try await stashes(in: worktree).contains { $0.sha == stash.sha }
    }

    /// 番号でしか消せないので、直前に調べ直す
    func dropStash(sha: String, in worktree: String) async throws {
        guard let stash = try await stashes(in: worktree).first(where: { $0.sha == sha }) else {
            throw OperationError(String(localized: "This stash no longer exists.", bundle: #bundle))
        }
        _ = try await runner.run(["stash", "drop", "-q", "stash@{\(stash.index)}"], in: worktree)
    }

    /// 消したスタッシュを一覧に戻す。git の仕組み上、元の位置ではなく一番上に入る
    func storeStash(_ stash: Stash, in worktree: String) async throws {
        _ = try await runner.run(["stash", "store", "-q", "-m", stash.message, stash.sha], in: worktree)
    }

    // MARK: 書き換わるファイル

    /// スタッシュを戻すと書き換わる可能性のあるファイル
    private func paths(changedBy stash: Stash, in worktree: String) async throws -> Set<String> {
        let base = stash.sha + "^1"
        var paths = Set(Parsers.fields(try await runner.run(
            ["diff-tree", "-r", "-z", "--no-renames", "--name-only", "--no-commit-id", base, stash.sha], in: worktree)))
        // スタッシュのあとで名前を変えたファイルには、新しい名前のほうに変更が入る
        let renames = Parsers.nameStatus(try await runner.run(
            ["diff", "--cached", "-z", "-M", "-l7000", "--diff-filter=R", "--name-status", base, "--"], in: worktree), source: .staged)
        for change in renames { if let old = change.oldPath, paths.contains(old) { paths.insert(change.path) } }
        // 3 番目の親には、新しいファイルが入っている
        if (try? await runner.run(["rev-parse", "-q", "--verify", stash.sha + "^3"], in: worktree)) != nil {
            paths.formUnion(Parsers.fields(try await runner.run(
                ["ls-tree", "-r", "-z", "--name-only", "--full-tree", stash.sha + "^3"], in: worktree)))
        }
        return paths
    }

    private static func isDirectory(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeDirectory
    }
}
