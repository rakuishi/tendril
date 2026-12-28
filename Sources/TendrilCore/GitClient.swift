import Foundation

/// 画面から使う git 操作。
public struct GitClient: Sendable {
    let runner: GitRunner

    public init(executable: String = "/usr/bin/git") {
        runner = GitRunner(executable: executable)
    }

    static let diffOptions = ["--no-color", "--no-ext-diff", "--no-textconv", "--submodule=short", "-M"]
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "ico", "icns"]
    static let maxPreviewBytes = 20_000_000

    // MARK: 作業場所

    public func repository(at path: String) async throws -> Repository? {
        async let remote = line(["remote", "get-url", "origin"], in: path)
        let data = try await runner.run(["worktree", "list", "--porcelain", "-z"], in: path)
        let worktrees = Parsers.worktrees(data)
        guard let main = worktrees.first else { return nil }
        return Repository(path: main.path, worktrees: worktrees.filter { !$0.isBare },
                          webURL: (try? await remote).flatMap(Repository.webURL))
    }

    /// ファイル監視の対象にする git の管理フォルダ
    public func gitDirectories(in worktree: String) async throws -> [String] {
        let data = try await runner.run(
            ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"], in: worktree)
        return Array(Set(Parsers.fields(data, separator: UInt8(ascii: "\n"))))
    }

    public func status(in worktree: String) async throws -> WorkingStatus {
        var status = Parsers.status(try await runner.run(
            ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all"], in: worktree))
        // Rebase の途中は、必ずブランチから離れている
        if status.branch == nil { status.operation = await rebaseState(in: worktree) }
        // 競合した Rebase の途中では CHERRY_PICK_HEAD もできることがあるので、Rebase を先に調べる
        if status.operation == nil { status.operation = await pausedOperation(branch: status.branch, in: worktree) }
        return status
    }

    public func refs(in worktree: String) async throws -> RefSnapshot {
        Parsers.refs(try await runner.run(
            ["for-each-ref", "--format=\(Parsers.refFormat)", "refs/heads", "refs/remotes", "refs/tags"], in: worktree))
    }

    public func hasRef(_ name: String, in worktree: String) async -> Bool {
        (try? await runner.run(["rev-parse", "-q", "--verify", name], in: worktree)) != nil
    }

    public func stashes(in worktree: String) async throws -> [Stash] {
        let arguments = ["stash", "list", "-z", "--no-show-signature", "--format=\(Parsers.stashFormat)"]
        do {
            return Parsers.stashes(try await runner.run(arguments, in: worktree))
        } catch is GitError {
            // 読んでいる途中で最後の 1 つが消えると、git は失敗する。もう一度読めば、空の一覧が返る
            return Parsers.stashes(try await runner.run(arguments, in: worktree))
        }
    }

    // MARK: 履歴

    public enum LogScope: Hashable, Sendable {
        case ref(String)
        /// ブランチの履歴に、上流にだけあるコミットも加える
        case branch(String, upstream: String)
        case stash(String)
    }

    public func log(_ scope: LogScope, limit: Int, in worktree: String) async throws -> [Commit] {
        var args = ["log", "-z", "--no-color", "--no-show-signature", "--format=\(Parsers.logFormat)", "-n", "\(limit)"]
        switch scope {
        case .ref(let ref): args += ["--date-order", ref]
        case .branch(let ref, let upstream): args += ["--date-order", ref, upstream]
        // スタッシュは内部用の親コミットを持つので、最初の親だけをたどる
        case .stash(let sha): args += ["--first-parent", sha]
        }
        return Parsers.commits(try await runner.run(args + ["--"], in: worktree))
    }

    /// other にあって ref に無いコミット
    public func commits(in other: String, notIn ref: String, limit: Int? = nil, worktree: String) async throws -> Set<String> {
        Set(Parsers.fields(try await runner.run(["rev-list"] + (limit.map { ["-n", "\($0)"] } ?? []) + [other, "^" + ref, "--"], in: worktree), separator: UInt8(ascii: "\n")))
    }

    /// ref のうち、まだ push していないコミット。上流が無ければ、どのリモートにも無いもの
    public func unpushedCommits(of ref: String, upstream: String?, limit: Int, worktree: String) async throws -> Set<String> {
        let output = try await runner.run(["rev-list", "-n", "\(limit)", ref, "--not", upstream ?? "--remotes", "--"], in: worktree)
        return Set(Parsers.fields(output, separator: UInt8(ascii: "\n")))
    }

    /// マージコミットは最初の親と比べる。
    public func files(of commit: Commit, isStash: Bool = false, in worktree: String) async throws -> [FileChange] {
        var files = try await files(sha: commit.sha, parent: commit.parents.first, in: worktree)
        // スタッシュの 3 番目の親には、未追跡のファイルが入っている
        if isStash, commit.parents.count == 3 {
            files += try await self.files(sha: commit.parents[2], parent: nil, in: worktree)
        }
        return files
    }

    private func files(sha: String, parent: String?, in worktree: String) async throws -> [FileChange] {
        let data = try await runner.run(
            ["diff-tree", "-r", "-z", "-M", "--name-status", "--no-commit-id"] + Self.revisions(sha, parent), in: worktree)
        return Parsers.nameStatus(data, source: .commit(sha: sha, parent: parent))
    }

    private static func revisions(_ sha: String, _ parent: String?) -> [String] {
        parent.map { [$0, sha] } ?? ["--root", sha]
    }

    // MARK: 差分

    static let maxFileLines = 5_000
    static let maxImages = 20

    /// コミット全体の差分。大きすぎるファイルは中身を省き、行数だけを返す。
    public func details(of commit: Commit, isStash: Bool = false, in worktree: String) async throws -> [FileDiffEntry] {
        let files = try await files(of: commit, isStash: isStash, in: worktree)
        var result: [FileDiffEntry] = []
        var budget = Parsers.maxDiffLines, images = 0
        var start = 0
        while start < files.count {
            // スタッシュの未追跡ファイルは比べる相手が違うので、まとまりごとに読む
            let source = files[start].source
            let group = Array(files[start...].prefix { $0.source == source })
            start += group.count
            guard case .commit(let sha, let parent) = source else { continue }
            let revisions = Self.revisions(sha, parent)
            let counts = Parsers.numstat(try await runner.run(
                ["diff-tree", "-r", "-z", "-M", "--numstat", "--no-commit-id"] + revisions, in: worktree))
            var included: Set<String> = []
            for file in group {
                let lines = (counts[file.path]?.added ?? 0) + (counts[file.path]?.removed ?? 0)
                if lines <= Self.maxFileLines, lines <= budget {
                    budget -= lines
                    included.insert(file.path)
                }
            }
            var args = ["-c", "core.quotePath=false", "diff-tree", "-p", "--no-commit-id", "--src-prefix=a/", "--dst-prefix=b/"]
                + Self.diffOptions + revisions + ["--"]
            if included.count < group.count {
                // 引数が長くなりすぎないよう、ここで読むのは 1000 ファイルまで
                included = Set(group.map(\.path).filter(included.contains).prefix(1000))
                args += group.filter { included.contains($0.path) }.flatMap { [$0.oldPath, $0.path].compactMap { $0 } }
            }
            let patches = included.isEmpty ? [:] : Parsers.splitPatch(try await runner.run(args, in: worktree))
            for file in group {
                try Task.checkCancellation()
                let count = counts[file.path]
                let diff: FileDiff
                if !included.contains(file.path) {
                    diff = .message(String(localized: "This change is too large to display", bundle: #bundle))
                } else if Self.isImage(file.path) {
                    images += 1
                    diff = images <= Self.maxImages ? try await self.diff(of: file, in: worktree) : .message(String(localized: "Image (not displayed)", bundle: #bundle))
                } else if let patch = patches[file.path] {
                    diff = Parsers.patch(patch)
                } else {
                    diff = try await self.diff(of: file, in: worktree)
                }
                result.append(FileDiffEntry(file: file, added: count?.added, removed: count?.removed, diff: diff))
            }
        }
        return result
    }

    static func isImage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    public func diff(of file: FileChange, in worktree: String) async throws -> FileDiff {
        if Self.isImage(file.path) {
            let (old, new) = await imageData(of: file, in: worktree)
            if old != nil || new != nil { return .image(old: old, new: new) }
        }
        if file.kind == .untracked { return untrackedDiff(path: file.path, in: worktree) }

        let args: [String]
        switch file.source {
        case .commit(let sha, let parent):
            args = ["diff-tree", "-p", "--no-commit-id"] + Self.diffOptions + Self.revisions(sha, parent)
        case .staged:
            args = ["diff", "--cached"] + Self.diffOptions
        case .unstaged:
            // 競合中は、自分側の内容と比べる
            args = ["diff"] + (file.kind == .conflicted ? ["--ours"] : []) + Self.diffOptions
        }
        let paths = [file.oldPath, file.path].compactMap { $0 }
        return Parsers.patch(try await runner.run(args + ["--"] + paths, in: worktree))
    }

    private func imageData(of file: FileChange, in worktree: String) async -> (Data?, Data?) {
        let old = file.oldPath ?? file.path
        func blob(_ spec: String) async -> Data? {
            try? await runner.run(["cat-file", "blob", spec], in: worktree)
        }
        switch file.source {
        case .commit(let sha, let parent):
            let before = parent == nil ? nil : await blob("\(parent!):\(old)")
            return (before, await blob("\(sha):\(file.path)"))
        case .staged:
            return (await blob("HEAD:\(old)"), await blob(":\(file.path)"))
        case .unstaged:
            let before = file.kind == .untracked ? nil : await blob(":\(old)")
            return (before, Self.regularFile(worktree + "/" + file.path))
        }
    }

    /// 通常のファイルだけを読む（シンボリックリンクの先やパイプは読まない）
    private static func regularFile(_ path: String) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? Int, size <= maxPreviewBytes else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    private func untrackedDiff(path: String, in worktree: String) -> FileDiff {
        let full = worktree + "/" + path
        if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: full) {
            return .message(String(localized: "Symbolic link → \(destination)", bundle: #bundle))
        }
        if path.hasSuffix("/") { return .message(String(localized: "This folder is another Git repository", bundle: #bundle)) }
        guard let data = Self.regularFile(full) else { return .message(String(localized: "Can’t display this file (too large or unreadable)", bundle: #bundle)) }
        if data.isEmpty { return .message(String(localized: "Empty file", bundle: #bundle)) }
        if data.prefix(8000).contains(0) { return .message(String(localized: "Binary file", bundle: #bundle)) }
        var rows = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        if rows.last?.isEmpty == true { rows.removeLast() }
        var lines = [DiffLine(kind: .hunk, text: String(localized: "@@ New file (\(rows.count) lines) @@", bundle: #bundle))]
        for (i, row) in rows.prefix(Parsers.maxDiffLines).enumerated() {
            lines.append(DiffLine(kind: .added, newNumber: i + 1, text: Parsers.displayText(row)))
        }
        if rows.count > Parsers.maxDiffLines {
            lines.append(DiffLine(kind: .note, text: String(localized: "Large file: showing the first \(Parsers.maxDiffLines) lines", bundle: #bundle)))
        }
        return .text(lines)
    }
}
