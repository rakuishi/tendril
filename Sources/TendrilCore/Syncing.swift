import Foundation

/// プッシュ先。git の設定から決める
public struct PushTarget: Equatable, Sendable {
    public let remote: String
    public let branch: String
    /// 今の上流を、同じ名前のリモートブランチに置き換えるときの、元の上流（origin/main など）
    public let replacedUpstream: String?
    let setsUpstream: Bool

    /// 画面に出す名前
    public var name: String { remote + "/" + branch }
    var ref: String { "refs/heads/" + branch }
    var trackingRef: String { "refs/remotes/" + name }
}

/// フォースプッシュで上書きした、または消した、リモートのブランチ
struct PushChange: Sendable {
    let target: PushTarget
    /// nil は、ブランチが無いこと
    let old: String?
    let new: String?
}

public enum PullResult: Sendable, Equatable {
    case upToDate, updated
    /// 取り込みは終わったが、退避した変更を戻すときに競合した。変更はスタッシュにも残っている
    case changesConflicted
    /// 競合して、載せ直しの途中で止まった
    case stopped
    /// 上流にあるのは、手元で書き換える前のコミットだけ。取り込まずに止めた
    case rewritten(PushTarget)
}

public enum PushResult: Sendable {
    case upToDate, pushed
    /// リモートの履歴を書き換えた。取り消せる
    case forced(UndoEntry)
}

/// 今のブランチに、プッシュするものがあるか
public enum PushNeed: Sendable {
    /// プッシュ先と同じ
    case none
    /// プッシュ先のほうが進んでいるだけ。送るなら、上書きになる
    case forceOnly
    case push
}

/// リモートとのやりとり
extension GitClient {
    public func hasRemote(in worktree: String) async -> Bool {
        (try? await runner.run(["remote"], in: worktree))?.isEmpty == false
    }

    // MARK: フェッチ・プル

    /// background のときは、利用者の操作の邪魔をしない（FETCH_HEAD を書き換えず、ログインも求めない）
    public func fetch(background: Bool = false, in worktree: String) async throws {
        let options = background ? ["--no-write-fetch-head", "--no-auto-maintenance"] : []
        _ = try await runner.run((background ? ["-c", "credential.interactive=false"] : [])
            + ["fetch", "-q", "--prune"] + options, in: worktree)
    }

    /// 取り込んでから、自分のコミットをその上に載せ直す（git pull --rebase と同じ）。
    /// 競合したら、途中で止まった状態のまま返す。
    /// 書き換える前のコミットを取り込もうとしているときは、evenIfRewritten でなければ止める
    public func pull(evenIfRewritten: Bool = false, in worktree: String) async throws -> PullResult {
        // 変更を退避するときに、マージの途中の状態が消えてしまう
        try await checkNoOperationInProgress(in: worktree)
        try await fetch(in: worktree)
        try Task.checkCancellation()
        if !evenIfRewritten, let target = await rewrittenTarget(in: worktree) { return .rewritten(target) }
        try Task.checkCancellation()
        // 載せ直しの途中で止めると中途半端な状態が残るので、ここからは中止を受け付けない
        return try await Task { try await rebaseOntoUpstream(in: worktree) }.value
    }

    /// Amend や Rebase で書き換えたあと、まだ送っていないときの送り先。
    /// 上流の先端が、前は今のブランチに入っていて今は無いなら、ほかの人の変更は含まれていない
    private func rewrittenTarget(in worktree: String) async -> PushTarget? {
        func isAncestor(_ a: String, _ b: String) async -> Bool {
            (try? await runner.run(["merge-base", "--is-ancestor", a, b], in: worktree)) != nil
        }
        guard let upstream = try? await line(["rev-parse", "-q", "--verify", "@{upstream}"], in: worktree),
              await !isAncestor(upstream, "HEAD"), await !isAncestor("HEAD", upstream), await hasIncluded(upstream, in: worktree),
              let target = try? await pushTarget(in: worktree),
              // 別のブランチに送る設定なら、上流を上書きする話にはならない
              (try? await line(["rev-parse", "--symbolic-full-name", "@{upstream}"], in: worktree)) == target.trackingRef
        else { return nil }
        return target
    }

    private func rebaseOntoUpstream(in worktree: String) async throws -> PullResult {
        let head = try await line(["rev-parse", "HEAD"], in: worktree)
        return switch try await runRebase(["rebase", "-q", "--autostash"], from: head, branch: nil, in: worktree) {
        case .upToDate: .upToDate
        case .finished: .updated
        case .changesConflicted: .changesConflicted
        case .stopped: .stopped
        }
    }

    // MARK: プッシュ

    /// 今のブランチのプッシュ先。いつも同じ名前のリモートブランチに送る。
    /// origin/main から作ったブランチは上流が origin/main になることがあり、そのまま送ると main を書き換えてしまうため
    public func pushTarget(in worktree: String) async throws -> PushTarget {
        guard let branch = try? await line(["symbolic-ref", "-q", "--short", "HEAD"], in: worktree) else {
            throw OperationError(String(localized: "Check out a branch before pushing.", bundle: #bundle))
        }
        func config(_ key: String) async -> String? { try? await line(["config", "--get", key], in: worktree) }
        let remotes = Parsers.fields(try await runner.run(["remote"], in: worktree), separator: UInt8(ascii: "\n"))
        let upstreamRemote = await config("branch.\(branch).remote"), merge = await config("branch.\(branch).merge")
        var candidates = [await config("branch.\(branch).pushRemote"), await config("remote.pushDefault"), upstreamRemote, "origin"].compactMap { $0 }
        if remotes.count == 1 { candidates += remotes }
        guard let remote = candidates.first(where: remotes.contains) else {
            throw OperationError(remotes.isEmpty ? String(localized: "This repository has no remote.", bundle: #bundle)
                : String(localized: "Couldn’t tell which remote to push to. Run “git push -u” once in Terminal.", bundle: #bundle), offersTerminal: !remotes.isEmpty)
        }
        guard let upstreamRemote, let merge else {
            return PushTarget(remote: remote, branch: branch, replacedUpstream: nil, setsUpstream: true)
        }
        // 取り込み元とは別のリモートに送る設定なら、上流はそのままにする
        let isSame = merge == "refs/heads/" + branch || (upstreamRemote != remote && upstreamRemote != ".")
        let upstream = merge.hasPrefix("refs/heads/") ? String(merge.dropFirst(11)) : merge
        return PushTarget(remote: remote, branch: branch,
                          replacedUpstream: isSame ? nil : (upstreamRemote == "." ? upstream : upstreamRemote + "/" + upstream),
                          setsUpstream: !isSame)
    }

    /// 上流が変わるときや、統合できる Fixup があるときは、差が無くてもプッシュする意味がある。
    /// 調べられないときは、押せば理由がわかるように、あるものとみなす
    public func pushNeed(refs: RefSnapshot, in worktree: String) async -> PushNeed {
        guard let target = try? await pushTarget(in: worktree), !target.setsUpstream,
              let head = try? await line(["rev-parse", "HEAD"], in: worktree),
              let remote = try? await line(["rev-parse", "-q", "--verify", target.trackingRef], in: worktree),
              (try? await runner.run(["merge-base", "--is-ancestor", head, remote], in: worktree)) != nil,
              let commits = try? await ownCommits(refs: refs, in: worktree), FixupSteps(commits) == nil else { return .push }
        return head == remote ? .none : .forceOnly
    }

    /// force でも、手元に取り込んでいない変更がリモートにあれば、git が断る
    public func push(_ target: PushTarget, force: Bool = false, in worktree: String) async throws -> PushResult {
        let new = try await line(["rev-parse", "HEAD"], in: worktree)
        let old = try? await line(["rev-parse", "-q", "--verify", target.trackingRef], in: worktree)
        var options = target.setsUpstream ? ["--set-upstream"] : []
        // リモートにまだ無いブランチでは、上書きするものが無い
        if force, let old {
            options += await hasIncluded(old, in: worktree) ? ["--force-with-lease=\(target.ref):\(old)"]
                : ["--force-with-lease=" + target.ref, "--force-if-includes"]
        }
        try await runPush(options, target, source: target.ref, in: worktree)
        guard let old, old != new else { return old == nil ? .pushed : .upToDate }
        if (try? await runner.run(["merge-base", "--is-ancestor", old, new], in: worktree)) != nil { return .pushed }
        let state = try await currentState(in: worktree)
        return .forced(UndoEntry(title: "Force Push", message: nil, before: state, after: state, stash: nil,
                                 push: PushChange(target: target, old: old, new: new),
                                 changesWorktree: false, backup: try BackupFolder()))
    }

    /// そのコミットが、今のブランチに入っていたことがあるか。あれば、上書きしても知らない変更は消えない。
    /// git の --force-if-includes も同じことを調べるが、リモートの記録が最後に変わった時刻より前の履歴は見ない。
    /// フォースプッシュを取り消すとその時刻が新しくなり、もう一度送れなくなるので、自分で調べる
    private func hasIncluded(_ commit: String, in worktree: String) async -> Bool {
        guard let branch = try? await line(["symbolic-ref", "-q", "HEAD"], in: worktree),
              let log = try? await runner.run(["rev-list", "-g", "-n", "1000", branch, "--"], in: worktree) else { return false }
        let entries = Set(Parsers.fields(log, separator: UInt8(ascii: "\n")))
        guard !entries.isEmpty,
              let missing = try? await runner.run(["rev-list", "-n", "1", commit, "--not"] + entries + ["--"], in: worktree) else { return false }
        return missing.isEmpty
    }

    /// リモートが自分の送ったときのままなら、上書き前（やり直しなら上書き後）に戻す
    func apply(_ push: PushChange, _ direction: UndoDirection, in worktree: String) async throws {
        let (current, goal) = direction == .undo ? (push.new, push.old) : (push.old, push.new)
        try await replaceRemote(push.target, from: current, to: goal, in: worktree)
    }

    /// リモートが current のままなら goal にする。nil は、ブランチが無いこと
    private func replaceRemote(_ target: PushTarget, from current: String?, to goal: String?, in worktree: String) async throws {
        let rejection = current == nil ? String(localized: "“\(target.name)” already exists on the remote.", bundle: #bundle)
            : goal == nil ? String(localized: "“\(target.name)” has changed on the remote. Fetch and check it again.", bundle: #bundle) : nil
        try await runPush(["--force-with-lease=\(target.ref):\(current ?? "")"], target, source: goal ?? "", rejection: rejection, in: worktree)
    }

    // MARK: リモートのブランチの削除

    /// ほかのどのブランチにも無い、消すと失われるコミットの数
    public func looseCommitCount(ofRemote branch: Branch, in worktree: String) async throws -> Int {
        Int(try await line(["rev-list", "--count", branch.refName, "--not", "--branches", "--exclude=" + branch.name, "--remotes", "--"], in: worktree)) ?? 0
    }

    /// 手元のブランチは消さない。画面で見たときからリモートが動いていたら、git が断る
    public func deleteRemoteBranch(_ branch: Branch, in worktree: String) async throws -> UndoEntry {
        let remotes = Parsers.fields(try await runner.run(["remote"], in: worktree), separator: UInt8(ascii: "\n"))
        guard let remote = remotes.filter({ branch.name.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) else {
            throw OperationError(String(localized: "Couldn’t tell which remote “\(branch.name)” is on.", bundle: #bundle))
        }
        let target = PushTarget(remote: remote, branch: String(branch.name.dropFirst(remote.count + 1)), replacedUpstream: nil, setsUpstream: false)
        try await replaceRemote(target, from: branch.sha, to: nil, in: worktree)
        let state = try await currentState(in: worktree)
        return UndoEntry(title: String(localized: "Delete Remote Branch", bundle: #bundle), message: nil, before: state, after: state, stash: nil,
                         push: PushChange(target: target, old: branch.sha, new: nil), changesWorktree: false, backup: try BackupFolder())
    }

    /// rejection は、git が断ったときの理由。無ければ、プッシュのときの説明を出す
    private func runPush(_ options: [String], _ target: PushTarget, source: String, rejection: String? = nil, in worktree: String) async throws {
        do {
            _ = try await runner.run(["push"] + options + [target.remote, source + ":" + target.ref], in: worktree)
        } catch let error as GitError {
            // [remote rejected] は、リモート側の決まり（ブランチの保護など）で断られたもの。理由は git の出力にある
            guard error.stderr.contains("! [rejected]") else { throw error }
            if let rejection { throw OperationError(rejection) }
            throw OperationError(["(fetch first)", "(non-fast-forward)"].contains { error.stderr.contains($0) }
                ? String(localized: "“\(target.name)” has commits you don’t have. Pull first.\nIf you just amended or rebased, hold ⌥ and click Push to force push.", bundle: #bundle)
                : String(localized: "“\(target.name)” has changes you haven’t brought in. Pull and check them first.", bundle: #bundle))
        }
    }
}
