import Foundation

/// 今の変更を混ぜられる、既存のコミット
public struct CommitTargets: Equatable, Sendable {
    /// 直前のコミット（Amend の対象）
    public var last: Commit?
    /// それより前の、Fixup の対象。新しい順
    public var fixups: [Commit] = []
    public init() {}
}

/// 積んである Fixup を、入れる先のコミットに統合する計画
public struct FixupPlan: Equatable, Sendable {
    /// 統合できる Fixup の数
    public let count: Int
    /// 送り先にもうあるコミットを作り直すので、フォースプッシュが要る
    public let rewritesPushed: Bool
    /// 送り先と同じで、統合しなければ送るものが無い
    public let isUpToDate: Bool
    let head: String
    let steps: FixupSteps
}

/// git rebase に渡す手順
struct FixupSteps: Equatable, Sendable {
    let count: Int
    /// 作り直す、一番古いコミット
    let oldest: Commit
    let todo: [String]

    /// commits は新しい順で、途中にマージを含まないもの。統合できるものが無ければ nil。
    /// 入れる先が見つからない Fixup は、ふつうのコミットとして残す
    init?(_ commits: [Commit]) {
        let commits = Array(commits.reversed())
        var fixups: [Int: [Int]] = [:]
        for (i, commit) in commits.enumerated() {
            guard let name = Self.targetName(of: commit.subject),
                  let target = Self.target(named: name, in: commits[..<i]) else { continue }
            fixups[target, default: []].append(i)
        }
        guard let first = fixups.keys.min() else { return nil }
        let moved = Set(fixups.values.joined())
        count = moved.count
        oldest = commits[first]
        todo = (first..<commits.count).filter { !moved.contains($0) }.flatMap { i in
            ["pick " + commits[i].sha] + (fixups[i] ?? []).map { "fixup " + commits[$0].sha }
        }
    }

    private static let prefix = "fixup! "

    /// 「fixup! 件名」の件名。Fixup への Fixup は、元のコミットに入れる
    static func targetName(of subject: String) -> String? {
        guard subject.hasPrefix(prefix) else { return nil }
        var name = Substring(subject)
        while name.hasPrefix(prefix) { name = name.dropFirst(prefix.count) }
        return String(name)
    }

    /// 同じ件名がいくつもあれば、git と同じく一番古いものとみなす
    private static func target(named name: String, in older: ArraySlice<Commit>) -> Int? {
        let candidates = older.indices.filter { targetName(of: older[$0].subject) == nil }
        return candidates.first { older[$0].subject == name }
            ?? (name.count >= 7 && name.allSatisfy(\.isHexDigit) ? candidates.first { older[$0].sha.hasPrefix(name) } : nil)
    }

    /// あとで同じコミットを指すメッセージ。件名では別のコミットになるなら、SHA で書く
    static func message(for commit: Commit, in commits: [Commit]) -> String {
        let older = Array(commits.reversed())
        let found = target(named: commit.subject, in: older[...]).map { older[$0].sha }
        return prefix + (found == commit.sha && !commit.subject.isEmpty ? commit.subject : commit.sha)
    }
}

extension GitClient {
    /// 今のブランチで作ったコミット。新しい順。
    /// 書き換えるとほかの人が困るので、デフォルトブランチに入っているものは含めない。
    /// 載せ直すとマージは消えてしまうので、マージがあれば、それより新しいものだけにする
    func ownCommits(refs: RefSnapshot, in worktree: String) async throws -> [Commit] {
        guard let head = refs.locals.first(where: \.isHead) else { return [] }
        var shared: [String] = []
        if let name = refs.defaultBranch() {
            shared = refs.remotes.filter { RefSnapshot.localName(ofRemote: $0.name) == name }.map(\.refName)
            if head.name != name, let local = refs.locals.first(where: { $0.name == name }) { shared.append(local.refName) }
        }
        let data = try await runner.run(["log", "-z", "--no-color", "--no-show-signature", "--first-parent", "--format=\(Parsers.logFormat)", "-n", "1000",
                                         head.refName] + shared.map { "^" + $0 } + ["--"], in: worktree)
        return Array(Parsers.commits(data).prefix { $0.parents.count < 2 })
    }

    /// 変更を混ぜられるコミット。すでに積んだ Fixup には混ぜない
    public func commitTargets(refs: RefSnapshot, in worktree: String) async throws -> CommitTargets {
        var targets = CommitTargets()
        guard await hasRef("HEAD", in: worktree) else { return targets }
        targets.last = try await log(.ref("HEAD"), limit: 1, in: worktree).first
        targets.fixups = try await ownCommits(refs: refs, in: worktree)
            .filter { $0.sha != targets.last?.sha && FixupSteps.targetName(of: $0.subject) == nil }
        return targets
    }

    /// ステージ済みの変更を、「fixup! 件名」のコミットとして積む。統合はプッシュのときに行う
    public func commitFixup(of commit: Commit, in worktree: String) async throws -> UndoEntry? {
        // マージの途中でコミットすると、それがマージのコミットになってしまう
        try await checkNoOperationInProgress(in: worktree)
        let commits = try await ownCommits(refs: refs(in: worktree), in: worktree)
        guard commits.contains(where: { $0.sha == commit.sha }) else {
            throw OperationError(String(localized: "“\(commit.subject)” is no longer on this branch. Choose the commit again.", bundle: #bundle))
        }
        return try await recording("Fixup", in: worktree) {
            _ = try await runner.run(["commit", "-q", "-F", "-"], input: Data(FixupSteps.message(for: commit, in: commits).utf8), in: worktree)
        }
    }

    /// 統合できる Fixup が無ければ nil
    public func fixupPlan(for target: PushTarget, in worktree: String) async throws -> FixupPlan? {
        guard await !isOperationInProgress(in: worktree) else { return nil }
        let commits = try await ownCommits(refs: refs(in: worktree), in: worktree)
        guard let head = commits.first?.sha, let steps = FixupSteps(commits) else { return nil }
        let remote = try? await line(["rev-parse", "-q", "--verify", target.trackingRef], in: worktree)
        var isPushed = false
        if let remote { isPushed = (try? await runner.run(["merge-base", "--is-ancestor", steps.oldest.sha, remote], in: worktree)) != nil }
        return FixupPlan(count: steps.count, rewritesPushed: isPushed, isUpToDate: remote == head, head: head, steps: steps)
    }

    /// 計画どおりに統合する。競合したら、Rebase と同じように途中で止まる
    public func integrateFixups(_ plan: FixupPlan, in worktree: String) async throws -> OperationResult {
        try await checkNoOperationInProgress(in: worktree)
        guard case .branch(let name) = try await headPosition(in: worktree), try await line(["rev-parse", "HEAD"], in: worktree) == plan.head else {
            throw OperationError(String(localized: "The branch has changed. Try again.", bundle: #bundle))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tendril-todo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data((plan.steps.todo.joined(separator: "\n") + "\n").utf8).write(to: file)
        // git の --autosquash は使わない。ほかの種類（squash! など）までまとめ、メッセージの編集を求めるため
        let editor = "cp '" + file.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return try await runRebase(["-c", "rebase.updateRefs=false", "-c", "sequence.editor=" + editor, "rebase", "-q", "-i", "--no-autosquash",
                                    "--empty=drop", "--autostash", plan.steps.oldest.parents.first ?? "--root"],
                                   from: plan.head, branch: "refs/heads/" + name, title: String(localized: "Integrate Fixups", bundle: #bundle), in: worktree)
    }
}
