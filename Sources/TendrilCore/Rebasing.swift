import Foundation

/// 途中で止まっている Rebase
public struct RebaseState: Equatable, Sendable {
    /// 載せ直しているブランチ。ブランチにいないまま始めたときは nil
    public let branch: String?
    /// 何個目のコミットで止まっているか
    public let step: Int
    public let total: Int
}

extension GitClient {
    /// ターミナルで始めたものも含む。git が .git に残す記録から読む
    func rebaseState(in worktree: String) async -> RebaseState? {
        guard let directory = await rebaseDirectory(in: worktree) else { return nil }
        func read(_ name: String) -> String? {
            (try? String(contentsOfFile: directory + "/" + name, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let isMerge = directory.hasSuffix("rebase-merge")
        let head = read("head-name")
        return RebaseState(branch: head.flatMap { $0.hasPrefix("refs/heads/") ? String($0.dropFirst(11)) : nil },
                           step: read(isMerge ? "msgnum" : "next").flatMap { Int($0) } ?? 0,
                           total: read(isMerge ? "end" : "last").flatMap { Int($0) } ?? 0)
    }

    private func rebaseDirectory(in worktree: String) async -> String? {
        guard let gitDir = try? await line(["rev-parse", "--path-format=absolute", "--git-dir"], in: worktree) else { return nil }
        if Self.exists(gitDir + "/rebase-merge") { return gitDir + "/rebase-merge" }
        // rebase-apply は git am（パッチの取り込み）でも使われる
        let apply = gitDir + "/rebase-apply"
        return Self.exists(apply) && !Self.exists(apply + "/applying") ? apply : nil
    }

    /// 中止すると消える作業があるか。競合したときのまま、何も触っていなければ false。判断できないときは true
    public func abortLosesWork(in worktree: String) async -> Bool {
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

    /// Rebase を始める前に戻す。退避していた未コミットの変更も、git が戻す
    public func abortRebase(in worktree: String) async throws {
        _ = try await runner.run(["rebase", "--abort"], in: worktree)
    }
}
