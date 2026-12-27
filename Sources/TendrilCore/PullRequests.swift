import Foundation

/// GitHub の PR。表示に使うものだけを持つ
public struct PullRequest: Equatable, Sendable {
    public enum State: Sendable { case draft, open, merged, closed }
    public enum Checks: Sendable { case passed, failed, running }
    public enum Review: Sendable { case approved, changesRequested, required }

    public let number: Int
    public let title: String
    public let url: URL
    public let state: State
    /// 取り込む先のブランチ
    public let base: String
    /// CI の結果。CI が無いときと、終わった PR では nil
    public let checks: Checks?
    public let review: Review?
    public let hasConflicts: Bool
    let branch: String
    let sha: String

    public var isOpen: Bool { state == .open || state == .draft }
}

extension [PullRequest] {
    /// 同じ名前のブランチから出した PR。開いているものを優先する。
    /// 終わった PR は、そのあとブランチが進んでいないときだけ返す（名前を使い回したときに、昔の PR を出さない）
    public func find(branch: String, sha: String?) -> PullRequest? {
        let same = filter { $0.branch == branch }.sorted { $0.number > $1.number }
        return same.first(where: \.isOpen) ?? same.first { $0.sha == sha }
    }
}

/// `gh` で PR を調べる。GitHub に送るのは「どのリポジトリか」だけで、認証は gh に任せる
public struct GitHubPullRequests: Sendable {
    let client: GitClient
    let gh: String

    public static let defaultPath = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: FileManager.default.isExecutableFile) ?? "/opt/homebrew/bin/gh"

    public init(client: GitClient, gh: String) {
        self.client = client
        self.gh = gh
    }

    /// GitHub のリポジトリでなければ空。gh が使えないときと、取得に失敗したときは nil
    public func load(in worktree: String) async -> [PullRequest]? {
        guard let repository = await GitHubAvatars(client: client).repository(in: worktree) else { return [] }
        guard FileManager.default.isExecutableFile(atPath: gh) else { return nil }
        // CI の結果は重いので、開いているものだけにする
        async let open = list(repository, state: "open", fields: Self.fields + ",mergeable,reviewDecision,statusCheckRollup")
        async let recent = list(repository, state: "all", fields: Self.fields)
        guard let opened = await open else { return nil }
        let finished = (await recent ?? []).filter { !$0.isOpen }
        return opened + finished
    }

    private static let fields = "number,title,url,state,isDraft,isCrossRepository,baseRefName,headRefName,headRefOid"

    private func list(_ repository: String, state: String, fields: String) async -> [PullRequest]? {
        let arguments = ["pr", "list", "--repo", "github.com/" + repository, "--state", state, "--limit", "100", "--json", fields]
        guard let data = try? await GitRunner.execute(gh, arguments, in: NSHomeDirectory()) else { return nil }
        return Self.parse(data)
    }

    static func parse(_ data: Data) -> [PullRequest]? {
        struct Item: Decodable {
            let number: Int, title: String, url: String, state: String, isDraft: Bool, isCrossRepository: Bool
            let baseRefName: String, headRefName: String, headRefOid: String
            let mergeable: String?, reviewDecision: String?, statusCheckRollup: [Check]?
        }
        guard let items = try? JSONDecoder().decode([Item].self, from: data) else { return nil }
        return items.compactMap { item in
            // 他人の Fork にある同じ名前のブランチは、手元のものとは別
            guard !item.isCrossRepository, let url = URL(string: item.url), url.scheme == "https", url.host == "github.com" else { return nil }
            let state: PullRequest.State = switch item.state {
            case "MERGED": .merged
            case "CLOSED": .closed
            default: item.isDraft ? .draft : .open
            }
            let review: PullRequest.Review? = switch item.reviewDecision {
            case "APPROVED": .approved
            case "CHANGES_REQUESTED": .changesRequested
            case "REVIEW_REQUIRED": .required
            default: nil
            }
            return PullRequest(number: item.number, title: item.title, url: url, state: state, base: item.baseRefName,
                               checks: Check.summary(item.statusCheckRollup ?? []), review: review,
                               hasConflicts: item.mergeable == "CONFLICTING", branch: item.headRefName, sha: item.headRefOid)
        }
    }

    /// CI の 1 件。GitHub Actions など（status と conclusion）と、古い形式（state）の 2 種類がある
    struct Check: Decodable {
        let name: String?, workflowName: String?, startedAt: String?
        let status: String?, conclusion: String?
        let context: String?, state: String?

        private var result: PullRequest.Checks {
            let value = state ?? (status == "COMPLETED" ? conclusion : nil)
            return switch value {
            case "SUCCESS", "NEUTRAL", "SKIPPED": .passed
            case "FAILURE", "ERROR", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "STARTUP_FAILURE": .failed
            default: .running
            }
        }

        /// 1 つでも失敗なら失敗、まだ終わっていないものがあれば実行中
        static func summary(_ checks: [Check]) -> PullRequest.Checks? {
            // 続けて push すると、古い実行は中止される。同じ CI の新しい実行があれば、数えない
            let results = checks.filter { old in
                old.conclusion != "CANCELLED" || !checks.contains {
                    $0.name == old.name && $0.workflowName == old.workflowName && ($0.startedAt ?? "") > (old.startedAt ?? "")
                }
            }.map(\.result)
            if results.isEmpty { return nil }
            return results.contains(.failed) ? .failed : results.contains(.running) ? .running : .passed
        }
    }
}
