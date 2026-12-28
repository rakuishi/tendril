import AppKit
import Observation
import TendrilCore

enum SidebarItem: Hashable {
    case changes
    case stash(String)
    /// refs/heads/... や refs/remotes/... の正式名。detached のときは HEAD
    case ref(String)
}

enum RepositoryOrder: String, CaseIterable {
    case name, recent
    var title: String { self == .name ? String(localized: "By Name") : String(localized: "Recently Used") }
}

/// 続けて選択を動かしている間は、重い処理を最後の 1 回だけにする。単発の操作ではすぐ実行する。
@MainActor
final class Settler {
    private var task: Task<Void, Never>?
    private var last = ContinuousClock.now - .seconds(1)

    func run(_ work: @escaping @MainActor () -> Void) {
        task?.cancel()
        let now = ContinuousClock.now
        defer { last = now }
        if now - last > .milliseconds(200) { return work() }
        task = Task {
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled { work() }
        }
    }
    func cancel() { task?.cancel() }
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    private static let pageSize = 500
    @ObservationIgnored private let defaults = UserDefaults.standard

    // 設定
    var roots: [String] { didSet { defaults.set(roots, forKey: "roots") } }
    var scanDepth: Int { didSet { defaults.set(scanDepth, forKey: "scanDepth") } }
    var gitPath: String { didSet { defaults.set(gitPath, forKey: "gitPath") } }
    var ghPath: String { didSet { defaults.set(ghPath, forKey: "ghPath") } }
    var editorApp: String { didSet { defaults.set(editorApp, forKey: "editorApp") } }
    var terminalApp: String { didSet { defaults.set(terminalApp, forKey: "terminalApp") } }
    /// 裏でフェッチする間隔（分）。0 ならしない
    var fetchInterval: Int { didSet { defaults.set(fetchInterval, forKey: "fetchInterval") } }
    /// Worktree を作るフォルダ。空なら、リポジトリの隣
    var worktreeFolder: String { didSet { defaults.set(worktreeFolder, forKey: "worktreeFolder") } }
    var order: RepositoryOrder { didSet { defaults.set(order.rawValue, forKey: "order"); recentForOrder = recent } }
    /// ピン留めしたリポジトリのパス。メインと Worktree はまとめて扱う
    var pinned: Set<String> { didSet { defaults.set(Array(pinned), forKey: "pinned") } }
    /// ②で折りたたんでいるセクション
    var collapsedSections: Set<String> { didSet { defaults.set(Array(collapsedSections), forKey: "collapsedSections") } }
    private var recent: [String: Double] { didSet { defaults.set(recent, forKey: "recent") } }

    /// 並び替えに使う控え。使っている最中に行が動かないよう、一覧の更新時にだけ取り直す
    private var recentForOrder: [String: Double] = [:]

    // ① 作業場所
    private(set) var repositories: [Repository] = []
    private(set) var statuses: [String: WorkingStatus] = [:]
    private(set) var isScanning = false
    /// ②③④に出している作業場所。操作もここに対して行う
    private(set) var worktreePath: String?
    /// ①で選んだが、まだ中身を読んでいる作業場所。揃うまで、②③④には前の場所を出しておく
    private(set) var pendingWorktree: String?

    // ② サイドバー
    private(set) var refs = RefSnapshot()
    private(set) var stashes: [Stash] = []
    private(set) var sidebarItem: SidebarItem = .changes

    // ③ 履歴
    private(set) var commits: [Commit] = []
    private(set) var graph: [GraphRow] = []
    /// 上流にだけあって、選んだブランチには無いコミット。薄く表示する
    private(set) var remoteOnly: Set<String> = []
    /// 履歴のうち、今のブランチに無いコミットと、それを調べたときの先端
    private(set) var notInHead: (head: String?, shas: Set<String>) = (nil, [])
    /// commits のうち、まだ push していないもの
    private(set) var unpushed: Set<String> = []
    private(set) var commitSHA: String?
    private(set) var hasMoreCommits = false
    private(set) var isLoadingCommits = false

    // ④ コミット全体の差分。読み込み中は nil
    private(set) var details: [FileDiffEntry]?

    // ③④ Changes の変更ファイルと、選んだファイルの差分
    private(set) var files: [WorkingFile] = []
    /// ④に差分を出しているファイル
    private(set) var filePath: String?
    /// 一覧で選んでいるファイル（複数可）。filePath を含む
    private(set) var selectedPaths: Set<String> = []
    private(set) var fileDiffs: [FileDiffEntry]?

    // 操作（AppModel+Operations.swift）
    var drafts: [String: String] { didSet { defaults.set(drafts, forKey: "drafts") } }
    /// Amend がオンの作業場所と、そのとき読み込んだ直前のメッセージ
    var amendMessages: [String: String] = [:]
    /// Merge の途中で、入力欄に入れておいたメッセージ
    @ObservationIgnored var mergeMessages: [String: String] = [:]
    /// Fixup を選んでいる作業場所と、混ぜる先の SHA（AppModel+Fixup.swift）
    var fixupTargets: [String: String] = [:]
    /// 今の作業場所で、変更を混ぜられるコミット
    private(set) var commitTargets = CommitTargets()
    /// commitTargets のうち、まだ push していないもの
    private(set) var unpushedTargets: Set<String> = []
    var isCommitting = false
    var confirmation: Confirmation?
    /// Stash する前に、名前を入れる画面を出しているか
    var isNamingStash = false
    /// 新しいブランチの名前を入れるシート（AppModel+Branches.swift）
    var newBranch: NewBranchRequest?
    /// ドラッグ中のもの。ドラッグをやめても残るので、次にマウスを押したときに消す
    @ObservationIgnored var dragged: DragItem?
    /// 次に読み直したときに、②で選ぶブランチ
    @ObservationIgnored var branchToReveal: String?
    var toast: Toast?
    /// 実行中の、リモートとのやりとり（AppModel+Remote.swift）
    var remoteAction: RemoteAction?
    @ObservationIgnored var remoteTask: Task<Void, Never>?
    @ObservationIgnored var backgroundFetch: Task<Void, Never>?
    /// リポジトリごとの、最後にフェッチした時刻
    @ObservationIgnored var lastFetches: [String: ContinuousClock.Instant] = [:]
    /// リポジトリごとの PR（PullRequestBadge.swift）
    var pullRequests: [String: [PullRequest]] = [:]
    @ObservationIgnored var pullRequestLoads: [String: (date: ContinuousClock.Instant, task: Task<Void, Never>)] = [:]
    /// gh でログインしている GitHub のアカウント（AccountFooter.swift）
    var account: GitHubAccount?
    /// ログインしていないと確かめられたとき。まだわからない間は false
    var isSignedOut = false
    @ObservationIgnored var accountLoad: ContinuousClock.Instant?
    @ObservationIgnored var toastTask: Task<Void, Never>?
    @ObservationIgnored var undoHistories: [String: UndoHistory] = [:]
    @ObservationIgnored var operationTask: Task<Void, Never>?

    var failure: Failure?

    @ObservationIgnored private var limit = pageSize
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    @ObservationIgnored private var filesTask: Task<Void, Never>?
    @ObservationIgnored private var diffTask: Task<Void, Never>?
    @ObservationIgnored private var switchTask: Task<Void, Never>?
    @ObservationIgnored private var switchDeadline: Task<Void, Never>?
    /// 切り替え先の、先に読み終わった分
    @ObservationIgnored private var arrived: WorktreeContents?
    @ObservationIgnored private let worktreeSettler = Settler()
    @ObservationIgnored private let sidebarSettler = Settler()
    @ObservationIgnored private let commitSettler = Settler()
    @ObservationIgnored private let fileSettler = Settler()
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var needsRefresh = false
    /// commitTargets を読んだときの状態
    @ObservationIgnored private var targetsSource: (head: String?, refs: RefSnapshot)?

    var client: GitClient { GitClient(executable: gitPath) }

    private init() {
        roots = defaults.stringArray(forKey: "roots") ?? [NSHomeDirectory() + "/Projects"]
        scanDepth = defaults.object(forKey: "scanDepth") as? Int ?? 2
        gitPath = defaults.string(forKey: "gitPath") ?? "/usr/bin/git"
        ghPath = defaults.string(forKey: "ghPath") ?? GitHubPullRequests.defaultPath
        editorApp = defaults.string(forKey: "editorApp") ?? "Visual Studio Code"
        terminalApp = defaults.string(forKey: "terminalApp") ?? "Terminal"
        fetchInterval = defaults.object(forKey: "fetchInterval") as? Int ?? 5
        worktreeFolder = defaults.string(forKey: "worktreeFolder") ?? ""
        order = RepositoryOrder(rawValue: defaults.string(forKey: "order") ?? "") ?? .name
        pinned = Set(defaults.stringArray(forKey: "pinned") ?? [])
        var collapsed = Set(defaults.stringArray(forKey: "collapsedSections") ?? ["stashes"])
        // Tags は数が多くなりやすいので、初めて出すときは閉じておく。前から使っている人の設定にも足す
        if collapsed.insert("seen:tags").inserted { collapsed.insert("tags") }
        collapsedSections = collapsed
        drafts = defaults.dictionary(forKey: "drafts") as? [String: String] ?? [:]
        recent = defaults.dictionary(forKey: "recent") as? [String: Double] ?? [:]
        recentForOrder = recent
    }

    // MARK: 表示用の値

    var worktree: Worktree? {
        repositories.lazy.flatMap(\.worktrees).first { $0.path == worktreePath }
    }
    var repository: Repository? {
        repositories.first { $0.worktrees.contains { $0.path == worktreePath } }
    }
    /// ①で選んでいる場所
    var selectedWorktreePath: String? { pendingWorktree ?? worktreePath }
    /// 操作してよい作業場所。切り替えの途中は、①で選んだ場所と見えている中身が違うので、操作を受け付けない
    var operablePath: String? { pendingWorktree == nil ? worktreePath : nil }
    var status: WorkingStatus { worktreePath.flatMap { statuses[$0] } ?? WorkingStatus() }
    var commit: Commit? { commits.first { $0.sha == commitSHA } }
    var file: WorkingFile? { files.first { $0.path == filePath } }

    /// 並び順・ピン留めを反映した一覧
    var visibleRepositories: [Repository] {
        func lastUsed(_ repo: Repository) -> Double { repo.worktrees.compactMap { recentForOrder[$0.path] }.max() ?? 0 }
        let sorted = order == .name ? repositories : repositories.enumerated().sorted {
            let (a, b) = (lastUsed($0.element), lastUsed($1.element))
            return a == b ? $0.offset < $1.offset : a > b
        }.map(\.element)
        return sorted.filter { pinned.contains($0.path) } + sorted.filter { !pinned.contains($0.path) }
    }

    // MARK: ① 作業場所

    func rescan() {
        scanTask?.cancel()
        isScanning = true
        scanTask = Task {
            let client = self.client
            let result = await RepositoryScanner(client: client).scan(roots: roots, depth: scanDepth)
            if Task.isCancelled { return }
            repositories = result.repositories
            recentForOrder = recent
            isScanning = false
            if !result.failures.isEmpty {
                failure = Failure(title: String(localized: "Some repositories couldn’t be read"), message: result.failures.joined(separator: "\n"))
            }
            let all = repositories.flatMap(\.worktrees).filter { !$0.isMissing }
            if let pendingWorktree, all.contains(where: { $0.path == pendingWorktree }) {
                // 切り替えの途中。このあと新しく読んだ中身に変わる
            } else if worktree == nil {
                let last = defaults.string(forKey: "lastWorktree")
                if let next = all.first(where: { $0.path == last }) ?? all.first { select(worktree: next.path, immediately: true) }
                else { cancelSwitch(); worktreePath = nil; clearDetail(); watcher = nil }
            } else {
                cancelSwitch()
                refresh()
            }
            let selected = selectedWorktreePath
            await withTaskGroup(of: (String, WorkingStatus?).self) { group in
                for tree in repositories.flatMap(\.worktrees) where !tree.isMissing && tree.path != selected {
                    group.addTask { (tree.path, try? await client.status(in: tree.path)) }
                }
                for await (path, status) in group where !Task.isCancelled {
                    if let status { update(status, at: path) }
                }
            }
        }
    }

    /// 中身が揃ってから、②③④を一度に入れ替える。先に空にすると、読み終わったときに行が割り込んで、ぶれて見える。
    /// immediately は、続けてその場所で操作するとき用。待たずに空にして切り替える
    func select(worktree path: String, immediately: Bool = false) {
        guard path != selectedWorktreePath || immediately else { return }
        guard let tree = repositories.flatMap(\.worktrees).first(where: { $0.path == path }), !tree.isMissing else { return }
        cancelSwitch()
        // 読み終わる前に、見えている場所へ戻った
        guard path != worktreePath else { return }
        if immediately {
            show(worktree: path)
            load(worktree: path)
        } else {
            pendingWorktree = path
            worktreeSettler.run { [self] in load(worktree: path) }
        }
    }

    private func cancelSwitch() {
        worktreeSettler.cancel(); switchTask?.cancel(); switchDeadline?.cancel()
        pendingWorktree = nil; switchTask = nil; switchDeadline = nil; arrived = nil
    }

    /// ②③④を空にして、新しい場所に切り替える。揃っていれば、続けて apply を呼ぶ
    private func show(worktree path: String) {
        cancelSwitch()
        worktreePath = path
        clearDetail()
        // 前の場所について聞いている画面は閉じる
        confirmation = nil; newBranch = nil; isNamingStash = false
        recent[path] = Date().timeIntervalSince1970
        defaults.set(path, forKey: "lastWorktree")
        watch(path)
        loadAvatars()
        // 行き来するたびに問い合わせない
        loadPullRequests(ifOlderThan: .seconds(60))
    }

    private func load(worktree path: String) {
        let task = Task {
            do {
                let contents = try await contents(of: path)
                try Task.checkCancellation()
                if pendingWorktree == path {
                    arrived = contents
                    // 最初に見える差分まで揃える。読めなくても切り替え、理由はそのあとの読み直しで出す
                    async let targets = try? commitTargets(contents.status, contents.refs, path: path)
                    async let diffs = try? diffs(of: contents.status.files.first, in: path)
                    let (newTargets, newDiffs) = await (targets, diffs)
                    try Task.checkCancellation()
                    // 差分を読んでいる間に、時間切れで先に出すことがある。そのときは取り消されて、ここには来ない
                    switchTask = nil // 自分を取り消さない
                    finishSwitch(to: path, contents)
                    if let newTargets { (commitTargets, unpushedTargets, targetsSource) = newTargets }
                    if let newDiffs, file != nil { diffTask?.cancel(); fileDiffs = newDiffs }
                } else {
                    apply(contents, path: path)
                }
            } catch {
                if Task.isCancelled { return }
                if pendingWorktree == path {
                    switchTask = nil // 自分を取り消さない
                    show(worktree: path)
                }
                report(error)
                detailTask = nil
                return
            }
            detailTask = nil
            if needsRefresh || targetsSource == nil { needsRefresh = false; refresh() }
        }
        guard pendingWorktree == path else { detailTask = task; return }
        switchTask = task
        // 時間がかかるときは、押したことがわかるように、先に切り替える
        switchDeadline = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, pendingWorktree == path else { return }
            if let arrived {
                finishSwitch(to: path, arrived)
                refresh()
            } else {
                switchTask = nil
                show(worktree: path)
                detailTask = task
            }
        }
    }

    private func finishSwitch(to path: String, _ contents: WorktreeContents) {
        show(worktree: path)
        apply(contents, path: path)
    }

    private func clearDetail() {
        for task in [detailTask, historyTask, filesTask, diffTask] { task?.cancel() }
        detailTask = nil
        needsRefresh = false
        branchToReveal = nil
        sidebarSettler.cancel()
        refs = RefSnapshot(); stashes = []; sidebarItem = .changes
        commitTargets = CommitTargets(); unpushedTargets = []; targetsSource = nil
        clearHistory()
    }

    private func clearHistory() {
        historyTask?.cancel(); filesTask?.cancel(); diffTask?.cancel()
        commitSettler.cancel(); fileSettler.cancel()
        commits = []; graph = []; remoteOnly = []; notInHead = (nil, []); unpushed = []; commitSHA = nil; hasMoreCommits = false; isLoadingCommits = false
        files = []; filePath = nil; selectedPaths = []; fileDiffs = nil; details = nil
        limit = Self.pageSize
    }

    private func watch(_ path: String) {
        watcher = nil
        Task {
            let gitDirs = (try? await client.gitDirectories(in: path)) ?? []
            guard worktreePath == path else { return }
            watcher = FileWatcher(paths: [path] + gitDirs) { AppModel.shared.refresh() }
            // 読んでから監視を始めるまでの間の変更を、取りこぼさない
            if !gitDirs.isEmpty { refresh() }
        }
    }

    // MARK: 更新

    /// リモートの情報は全 Worktree で共有なので、①の ahead / behind もまとめて読み直す
    func refreshStatuses(of repository: Repository) async {
        for tree in repository.worktrees where !tree.isMissing && tree.path != worktreePath {
            if let status = try? await client.status(in: tree.path) { update(status, at: tree.path) }
        }
    }

    /// 選んでいる作業場所を読み直す。実行中に呼ばれたら、終わったあとにもう一度だけ行う。
    func refresh() {
        guard let path = worktreePath else { return }
        if detailTask != nil { needsRefresh = true; return }
        detailTask = Task {
            do {
                let contents = try await contents(of: path)
                try Task.checkCancellation()
                apply(contents, path: path)
                // コミットやブランチが変わったときだけ読み直す
                if targetsSource?.head != contents.status.head || targetsSource?.refs != contents.refs {
                    let targets = try await commitTargets(contents.status, contents.refs, path: path)
                    try Task.checkCancellation()
                    if worktreePath == path { (commitTargets, unpushedTargets, targetsSource) = targets }
                }
            } catch {
                report(error)
            }
            if Task.isCancelled { return }
            detailTask = nil
            if needsRefresh { needsRefresh = false; refresh() }
        }
    }

    private struct WorktreeContents {
        let status: WorkingStatus, refs: RefSnapshot, stashes: [Stash]
    }

    private func contents(of path: String) async throws -> WorktreeContents {
        async let status = client.status(in: path)
        async let refs = client.refs(in: path)
        async let stashes = client.stashes(in: path)
        return try await WorktreeContents(status: status, refs: refs, stashes: stashes)
    }

    private typealias Targets = (CommitTargets, Set<String>, (head: String?, refs: RefSnapshot)?)

    private func commitTargets(_ status: WorkingStatus, _ refs: RefSnapshot, path: String) async throws -> Targets {
        let targets = try await client.commitTargets(refs: refs, in: path)
        let head = refs.locals.first(where: \.isHead)
        let upstream = head.flatMap { $0.isUpstreamGone ? nil : $0.upstream }
        let unpushed = refs.remotes.isEmpty || targets.last == nil ? []
            : try await client.unpushedCommits(of: "HEAD", upstream: upstream, limit: 1000, worktree: path)
        return (targets, unpushed, (status.head, refs))
    }

    private func update(_ status: WorkingStatus, at path: String) {
        // ターミナルで進めたときも含めて、Rebase が先に進んだら、途中の操作の記録は使えない
        if let old = statuses[path]?.operation, !old.isSamePlace(as: status.operation) { undoHistories[path]?.forgetRebaseSteps() }
        let isNew = status.operation != nil && status.operation?.kind != statuses[path]?.operation?.kind
        if statuses[path] != status { statuses[path] = status }
        if isNew { endAmending(at: path) }
        if status.operation?.kind == .merge {
            // git が用意したメッセージを、書きかけが無ければ入れておく
            if isNew, let message = status.operation?.message, drafts[path] ?? message == message {
                drafts[path] = message
                mergeMessages[path] = message
            }
        } else if let message = mergeMessages.removeValue(forKey: path), drafts[path] == message {
            drafts[path] = nil
        }
    }

    private func apply(_ contents: WorktreeContents, path: String) {
        let (status, newRefs, newStashes) = (contents.status, contents.refs, contents.stashes)
        let historyChanged = newRefs != refs || newStashes != stashes || statuses[path]?.head != status.head
        let branchChanged = worktree.map { $0.branch != status.branch } ?? false
        update(status, at: path)
        if refs != newRefs { refs = newRefs }
        if stashes != newStashes { stashes = newStashes }

        if let name = branchToReveal, let branch = refs.locals.first(where: { $0.name == name }) {
            branchToReveal = nil
            select(sidebar: .ref(branch.refName))
        }
        let exists = switch sidebarItem {
        case .changes: true
        case .stash(let sha): stashes.contains { $0.sha == sha }
        case .ref(let ref): ref == "HEAD" ? status.branch == nil : refs.sha(of: ref) != nil
        }
        if !exists {
            PaneController.current?.leaveHistory()
            select(sidebar: .changes)
        } else if sidebarItem == .changes {
            showChanges()
        } else if historyChanged {
            loadHistory()
        }
        if branchChanged { Task { await reloadRepository(at: path) } }
    }

    /// ブランチが切り替わったときや Worktree が増減したとき、①の表示も合わせる
    func reloadRepository(at path: String) async {
        guard let updated = try? await client.repository(at: path),
              let index = repositories.firstIndex(where: { $0.path == updated.path }) else { return }
        if repositories[index] != updated { repositories[index] = updated }
        await refreshStatuses(of: updated)
    }

    /// 作ったブランチを②で選ぶ。一覧に出てくるのは、次に読み直したとき
    func reveal(branch name: String) {
        branchToReveal = name
        collapsedSections.remove("branches")
        if let folder = name.split(separator: "/").first, name.contains("/") { collapsedSections.remove(folderKey("branches", String(folder))) }
    }

    /// ②のフォルダの開閉は、リポジトリごとに覚える
    func folderKey(_ section: String, _ name: String) -> String { "folder:\(repository?.path ?? ""):\(section)/\(name)" }

    // MARK: ② → ③

    func select(sidebar item: SidebarItem) {
        guard item != sidebarItem else { return }
        sidebarItem = item
        clearHistory()
        sidebarSettler.run { [self] in
            if item == .changes { showChanges() } else { loadHistory() }
        }
    }

    func loadMoreCommits() {
        guard hasMoreCommits, !isLoadingCommits else { return }
        limit += Self.pageSize
        loadHistory()
    }

    private func showChanges() {
        setFiles(status.files)
    }

    private func loadHistory() {
        guard let path = worktreePath else { return }
        let scope: GitClient.LogScope
        let tip: String?
        var upstream: String?
        // push していないコミットを調べるブランチと、その上流
        var pushing: (ref: String, upstream: String?)?
        switch sidebarItem {
        case .changes: return
        case .stash(let sha): (scope, tip) = (.stash(sha), sha)
        case .ref(let ref):
            if let branch = refs.locals.first(where: { $0.refName == ref }) {
                let tracked = refs.remotes.first { $0.name == branch.upstream }?.refName
                if branch.behind > 0 { upstream = tracked }
                // リモートが無ければ、push する先も無い
                if branch.ahead > 0 || tracked == nil, !refs.remotes.isEmpty { pushing = (ref, tracked) }
            }
            scope = upstream.map { .branch(ref, upstream: $0) } ?? .ref(ref)
            tip = ref == "HEAD" ? status.head : refs.sha(of: ref)
        }
        historyTask?.cancel()
        isLoadingCommits = true
        let limit = limit, other = upstream, pushed = pushing, head = status.head
        historyTask = Task {
            do {
                let result = try await client.log(scope, limit: limit, in: path)
                let isStash = if case .stash = scope { true } else { false }
                var missing: Set<String> = []
                if let other, let tip { missing = try await client.commits(in: other, notIn: tip, limit: limit, worktree: path) }
                var waiting: Set<String> = []
                if let pushed { waiting = try await client.unpushedCommits(of: pushed.ref, upstream: pushed.upstream, limit: limit, worktree: path) }
                var outside: Set<String> = []
                if !isStash, let head {
                    for ref in [tip, other].compactMap({ $0 }) where ref != head {
                        outside.formUnion(try await client.commits(in: ref, notIn: head, worktree: path))
                    }
                }
                let marked = missing
                let rows = await Task.detached {
                    CommitGraph.layout(result, firstParentOnly: isStash, leading: other == nil ? nil : tip, marked: marked)
                }.value
                try Task.checkCancellation()
                commits = result
                graph = rows
                remoteOnly = missing
                notInHead = (head, outside)
                unpushed = waiting
                hasMoreCommits = result.count >= limit
                isLoadingCommits = false
                loadAvatars()
                if commit == nil {
                    commitSHA = nil
                    select(commit: result.first { $0.sha == tip }?.sha ?? result.first?.sha)
                }
            } catch {
                if Task.isCancelled { return }
                isLoadingCommits = false
                // 読んでいる間に、⌘Z やターミナルでブランチが消えることがある。読み直せば、一覧からも外れる
                if case .ref(let ref) = scope, ref != "HEAD", await !client.hasRef(ref, in: path) { return refresh() }
                if case .branch(let ref, _) = scope, await !client.hasRef(ref, in: path) { return refresh() }
                report(error)
            }
        }
    }

    // MARK: ③ → ④

    func select(commit sha: String?) {
        guard sha != commitSHA else { return }
        commitSHA = sha
        filesTask?.cancel()
        details = nil
        guard commit != nil else { return }
        commitSettler.run { [self] in loadDetails() }
    }

    private func loadDetails() {
        guard let commit, let path = worktreePath else { return }
        let isStash = stashes.contains { $0.sha == commit.sha }
        filesTask = Task {
            do {
                let result = try await client.details(of: commit, isStash: isStash, in: path)
                try Task.checkCancellation()
                details = result
            } catch { report(error) }
        }
    }

    private func setFiles(_ newFiles: [WorkingFile]) {
        if files != newFiles { files = newFiles }
        var remaining = selectedPaths.intersection(newFiles.map(\.path))
        if file == nil {
            filePath = newFiles.first { remaining.contains($0.path) }?.path ?? newFiles.first?.path
            fileDiffs = nil
        }
        if let filePath { remaining.insert(filePath) }
        if selectedPaths != remaining { selectedPaths = remaining }
        loadDiff()
    }

    func select(file path: String) { select(files: [path]) }

    /// 複数を選んだときは、④には今の表示を残す。1 つ増えたときは、増えたものを出す
    func select(files paths: Set<String>) {
        guard !paths.isEmpty else { return }
        let added = paths.subtracting(selectedPaths)
        selectedPaths = paths
        if added.count == 1, let path = added.first { show(file: path) }
        else if !paths.contains(filePath ?? "") { show(file: files.first { paths.contains($0.path) }?.path) }
    }

    private func show(file path: String?) {
        guard path != filePath else { return }
        filePath = path
        fileDiffs = nil
        diffTask?.cancel()
        fileSettler.run { [self] in loadDiff() }
    }

    private func loadDiff() {
        diffTask?.cancel()
        guard let file, let path = worktreePath else { fileDiffs = nil; return }
        diffTask = Task {
            do {
                let result = try await diffs(of: file, in: path)
                try Task.checkCancellation()
                if fileDiffs != result { fileDiffs = result }
            } catch { report(error) }
        }
    }

    private func diffs(of file: WorkingFile?, in path: String) async throws -> [FileDiffEntry] {
        var result: [FileDiffEntry] = []
        for change in file?.changes ?? [] {
            let diff = try await client.diff(of: change, in: path)
            var added: Int?, removed: Int?
            if case .text(let lines) = diff {
                added = lines.count { $0.kind == .added }
                removed = lines.count { $0.kind == .removed }
            }
            result.append(FileDiffEntry(file: change, added: added, removed: removed, diff: diff))
        }
        return result
    }

    func report(_ error: Error) {
        if Task.isCancelled { return }
        reportFailure(String(localized: "Couldn’t read the repository"), error)
    }

    func togglePin(_ repo: Repository) { pinned.formSymmetricDifference([repo.path]) }

    // MARK: 外部アプリ

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// ファイルを、Finder でのダブルクリックと同じアプリで開く。消したファイルは開けない
    func openFiles(_ files: [WorkingFile]) {
        guard let root = worktreePath else { return }
        for file in files {
            let url = URL(fileURLWithPath: root + "/" + file.path)
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            NSWorkspace.shared.open(url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                guard let error else { return }
                let message = error.localizedDescription
                Task { @MainActor in
                    AppModel.shared.failure = Failure(title: String(localized: "Couldn’t open “\(url.lastPathComponent)”"), message: message)
                }
            }
        }
    }

    func open(_ path: String, with app: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", app, path]
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { process in
            guard process.terminationStatus != 0 else { return }
            Task { @MainActor in
                AppModel.shared.failure = Failure(title: String(localized: "Couldn’t open “\(app)”"),
                                                  message: String(localized: "Check the app name in Settings (⌘,)."))
            }
        }
        do { try process.run() } catch { reportFailure(String(localized: "Couldn’t open “\(app)”"), error) }
    }
}
