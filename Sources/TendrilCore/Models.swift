import Foundation

public struct Repository: Identifiable, Hashable, Sendable {
    /// メインの作業ツリー（bare の場合はリポジトリ自体）のパス
    public let path: String
    public let worktrees: [Worktree]
    /// origin の Web ページ
    public let webURL: URL?
    /// メインの作業ツリーと path が同じなので、一覧で区別できるようにする
    public var id: String { "repo:" + path }
    public var name: String { (path as NSString).lastPathComponent }

    public init(path: String, worktrees: [Worktree], webURL: URL? = nil) {
        self.path = path
        self.worktrees = worktrees
        self.webURL = webURL
    }

    /// リモートの URL から、ブラウザで開くアドレスを作る。ユーザー名やトークンは含めない。
    /// フォルダのパスや、~/.ssh/config で付けた別名（点の無いホスト名）など、Web のアドレスがわからないものは nil
    static func webURL(fromRemote remote: String) -> URL? {
        var result = URLComponents()
        if remote.contains("://") {
            guard let url = URLComponents(string: remote), let scheme = url.scheme?.lowercased(),
                  ["https", "http", "ssh", "git"].contains(scheme) else { return nil }
            result.scheme = scheme == "http" ? "http" : "https"
            result.host = url.host
            result.path = url.path
            // ssh の番号は、Web のものとは別
            if scheme.hasPrefix("http") { result.port = url.port }
        } else {
            // git@github.com:owner/repo.git の形
            guard let colon = remote.firstIndex(of: ":"), !remote[..<colon].contains("/") else { return nil }
            let path = remote[remote.index(after: colon)...]
            result.scheme = "https"
            result.host = remote[..<colon].split(separator: "@").last.map(String.init)
            result.path = path.hasPrefix("/") ? String(path) : "/" + path
        }
        while result.path.hasSuffix("/") { result.path.removeLast() }
        if result.path.hasSuffix(".git") { result.path.removeLast(4) }
        guard let host = result.host, host.contains("."), result.path.count > 1 else { return nil }
        return result.url
    }
}

public struct Worktree: Identifiable, Hashable, Sendable {
    public let path: String
    public let head: String?
    /// refs/heads/ を除いた名前。detached のときは nil
    public let branch: String?
    public let isMain: Bool
    public let isBare: Bool
    /// フォルダが消えているなど、prune の対象
    public let isMissing: Bool
    public var id: String { path }

    public init(path: String, head: String?, branch: String?, isMain: Bool, isBare: Bool, isMissing: Bool) {
        self.path = path
        self.head = head
        self.branch = branch
        self.isMain = isMain
        self.isBare = isBare
        self.isMissing = isMissing
    }

    public var title: String {
        branch ?? head.map { "(\($0.prefix(7)))" } ?? (path as NSString).lastPathComponent
    }
}

public struct WorkingStatus: Equatable, Sendable {
    public var head: String?
    public var branch: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var staged: [FileChange] = []
    public var unstaged: [FileChange] = []
    public var operation: OperationState?

    public init() {}

    public var changedFileCount: Int { Set((staged + unstaged).map(\.path)).count }
    public var conflictCount: Int { unstaged.count { $0.kind == .conflicted } }
    public var isDirty: Bool { !staged.isEmpty || !unstaged.isEmpty }
}

/// Changes の 1 ファイル。ステージ済みと未ステージの変更をまとめて扱う。
public struct WorkingFile: Identifiable, Hashable, Sendable {
    public let path: String
    public let staged: FileChange?
    public let unstaged: FileChange?
    public var id: String { path }

    /// 一覧に出す変更の種類
    public var change: FileChange { staged ?? unstaged! }
    public var changes: [FileChange] { [staged, unstaged].compactMap { $0 } }
    /// 競合中のファイルと、中にある別のリポジトリは、チェックボックスでは扱わない
    /// チェックを付け外しできる。競合中のファイルは、付けると解決済みになる
    public var canCheck: Bool { canToggle || isConflicted }
    public var canToggle: Bool { unstaged?.kind != .conflicted && !path.hasSuffix("/") }

    public var isConflicted: Bool { unstaged?.kind == .conflicted }

    init?(path: String, staged: FileChange?, unstaged: FileChange?) {
        guard staged != nil || unstaged != nil else { return nil }
        self.path = path
        self.staged = staged
        self.unstaged = unstaged
    }
}

extension WorkingStatus {
    /// パスの順に並べた変更ファイル
    public var files: [WorkingFile] {
        let staged = Dictionary(self.staged.map { ($0.path, $0) }) { first, _ in first }
        let unstaged = Dictionary(self.unstaged.map { ($0.path, $0) }) { first, _ in first }
        return Set(staged.keys).union(unstaged.keys).sorted().compactMap {
            WorkingFile(path: $0, staged: staged[$0], unstaged: unstaged[$0])
        }
    }
}

public struct Branch: Identifiable, Hashable, Sendable {
    public let refName: String
    public let name: String
    public let sha: String
    public let isHead: Bool
    public let upstream: String?
    public let ahead: Int
    public let behind: Int
    public let isUpstreamGone: Bool
    /// このブランチをチェックアウトしている作業ツリー
    public let worktreePath: String?
    public var id: String { refName }
}

/// コミットを指すタグ
public struct Tag: Identifiable, Hashable, Sendable {
    public let refName: String
    public let name: String
    /// 指しているコミット
    public let sha: String
    /// 注釈付きなら付けた日時、軽量タグならコミットの日時
    public let date: Date
    /// 注釈付きのときの、メッセージの 1 行目。軽量タグなら nil
    public let message: String?
    public var id: String { refName }
}

public struct RefLabel: Hashable, Sendable {
    public enum Kind: Sendable { case head, local, remote, tag }
    public let name: String
    public let kind: Kind
}

public struct RefSnapshot: Equatable, Sendable {
    public var locals: [Branch] = []
    public var remotes: [Branch] = []
    /// 新しい順
    public var tags: [Tag] = []
    /// コミットの SHA → 付いているブランチ・タグ
    public var labels: [String: [RefLabel]] = [:]
    /// リモート名 → デフォルトブランチの名前（origin/HEAD の指す先）
    var defaultBranches: [String: String] = [:]
    public init() {}

    /// ブランチやタグが指しているコミット。無くなっていれば nil
    public func sha(of refName: String) -> String? {
        (locals + remotes).first { $0.refName == refName }?.sha ?? tags.first { $0.refName == refName }?.sha
    }

    /// remote を渡さなければ、手元のブランチの中でのデフォルト。origin/HEAD が無ければ、main か master とみなす
    public func defaultBranch(ofRemote remote: String? = nil) -> String? {
        if let name = defaultBranches[remote ?? "origin"] ?? (remote == nil ? defaultBranches.min { $0.key < $1.key }?.value : nil) { return name }
        let names = Set(remote.map { remote in remotes.map { $0.name.removingPrefix(remote + "/") } } ?? locals.map(\.name))
        return ["main", "master"].first(where: names.contains)
    }
}

public struct Stash: Identifiable, Hashable, Sendable {
    public let index: Int
    public let sha: String
    public let date: Date
    public let message: String
    public var id: String { sha }
}

public struct Commit: Identifiable, Hashable, Sendable {
    public let sha: String
    public let parents: [String]
    public let author: String
    public let email: String
    public let date: Date
    public let subject: String
    public let body: String
    public var id: String { sha }
    public var shortSHA: String { String(sha.prefix(7)) }

    public init(sha: String, parents: [String], author: String = "", email: String = "",
                date: Date = .distantPast, subject: String = "", body: String = "") {
        self.sha = sha
        self.parents = parents
        self.author = author
        self.email = email
        self.date = date
        self.subject = subject
        self.body = body
    }
}

public struct FileChange: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case added = "A", modified = "M", deleted = "D", renamed = "R", copied = "C"
        case typeChanged = "T", untracked = "?", conflicted = "U"
    }
    public enum Source: Hashable, Sendable {
        /// parent が nil なら最初のコミット（空との比較）
        case commit(sha: String, parent: String?)
        case staged, unstaged
    }
    public let path: String
    public let oldPath: String?
    public let kind: Kind
    public let source: Source
    public var id: String { "\(source)|\(path)" }

    public init(path: String, oldPath: String? = nil, kind: Kind, source: Source) {
        self.path = path
        self.oldPath = oldPath
        self.kind = kind
        self.source = source
    }
}

public struct DiffLine: Hashable, Sendable {
    public enum Kind: Sendable { case hunk, context, added, removed, note }
    public let kind: Kind
    public let oldNumber: Int?
    public let newNumber: Int?
    public let text: String

    public init(kind: Kind, oldNumber: Int? = nil, newNumber: Int? = nil, text: String) {
        self.kind = kind
        self.oldNumber = oldNumber
        self.newNumber = newNumber
        self.text = text
    }
}

public enum FileDiff: Equatable, Sendable {
    case text([DiffLine])
    case image(old: Data?, new: Data?)
    /// 差分の代わりに出す説明（バイナリ、内容の変更なし など）
    case message(String)
}

/// 1 ファイル分の差分と、追加・削除の行数（バイナリは nil）
public struct FileDiffEntry: Equatable, Sendable {
    public let file: FileChange
    public let added: Int?
    public let removed: Int?
    public let diff: FileDiff

    public init(file: FileChange, added: Int?, removed: Int?, diff: FileDiff) {
        self.file = file
        self.added = added
        self.removed = removed
        self.diff = diff
    }
}

/// 一覧に出す日時。GitHub の relative-time-element と同じく、30 日以内は 1 つの単位の相対時間、それより前は日付にする
public enum ListedDate: Equatable, Sendable {
    /// 過去は負の数。秒は 0（今）だけ
    case relative(Int, Calendar.Component)
    /// 今年なら月日、それより前は年月日
    case absolute(String)

    public init(_ date: Date, now: Date = .now, calendar: Calendar = .current) {
        let seconds = now.timeIntervalSince(date), sign = seconds < 0 ? 1 : -1
        let elapsed = Int(abs(seconds)), minutes = elapsed / 60
        // 「昨日」は 24 時間前ではなく、暦の日で数える
        let days = abs(calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0)
        // 次の単位に近いものは切り上げる（55 分から 1 時間、6 日から 1 週間）
        let hours = minutes / 60 + (minutes % 60 >= 55 ? 1 : 0)
        if minutes == 0 { self = .relative(0, .second) }
        else if hours == 0 { self = .relative(sign * minutes, .minute) }
        else if hours < 21 || days == 0 { self = .relative(sign * hours, .hour) }
        else if days < 6 { self = .relative(sign * days, .day) }
        else if days <= 30 { self = .relative(sign * Int((Double(days) / 7).rounded()), .weekOfMonth) }
        else {
            let c = calendar.dateComponents([.year, .month, .day], from: date)
            let day = "\(c.month ?? 0)/\(c.day ?? 0)"
            self = .absolute(c.year == calendar.component(.year, from: now) ? day : "\(c.year ?? 0)/" + day)
        }
    }
}
