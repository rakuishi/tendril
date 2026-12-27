import CryptoKit
import Foundation

/// 利用者にそのまま見せる失敗の理由
public struct OperationError: Error, LocalizedError, Equatable, Sendable {
    public let message: String
    /// 続きをターミナルで行う必要があるか
    public let offersTerminal: Bool
    public var errorDescription: String? { message }
    init(_ message: String, offersTerminal: Bool = false) { (self.message, self.offersTerminal) = (message, offersTerminal) }
}

/// 控えの置き場所。使われなくなったらフォルダごと消す
public final class BackupFolder: Sendable {
    private static let prefix = "tendril-undo-"
    /// 起動しているアプリごとに分ける。番号（pid）を付けて、終わったアプリのものを見分ける
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(prefix + "\(ProcessInfo.processInfo.processIdentifier)")

    /// 終了するときに呼ぶ。アプリが終わるときは deinit が呼ばれないので、まとめて消す
    public static func removeAll() { try? FileManager.default.removeItem(at: root) }

    /// 異常終了などで残ったものを消す。ほかに起動している Tendril のものは残す
    public static func removeLeftovers() { removeLeftovers(in: FileManager.default.temporaryDirectory) }

    static func removeLeftovers(in directory: URL) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(prefix) {
            guard let pid = pid_t(name.dropFirst(prefix.count)), pid > 0, kill(pid, 0) != 0, errno == ESRCH else { continue }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
    }

    let url: URL
    init() throws {
        url = Self.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
    deinit { try? FileManager.default.removeItem(at: url) }

    /// APFS では複製に容量も時間もほとんどかからない。シンボリックリンクはリンクのまま写す
    func copy(_ path: String) throws -> URL {
        let copy = url.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)
        return copy
    }
}

/// ある時点の、操作の対象になるものの状態
struct RepositoryState: Sendable {
    /// まだコミットが無ければ nil
    let head: String?
    /// refs/heads/... 。ブランチにいなければ nil
    let branch: String?
    let indexDigest: Data
    let indexCopy: URL?
    /// 作業ツリーのファイルの控え。nil はファイルが無いこと
    let files: [String: URL?]
}

/// 取り消せる操作 1 つ分。前後の状態を持つので、取り消しとやり直しの両方に使える
public struct UndoEntry: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    /// コミットのときの、入力されたメッセージ
    public let message: String?
    let before: RepositoryState
    let after: RepositoryState
    let stash: StashChange?
    var push: PushChange?
    /// ブランチや Worktree の変更。あれば、ほかの状態は見ない
    var refs: RefChange?
    /// Rebase の記録なら true。before と after は、ブランチと先端のコミットだけを持つ
    public internal(set) var isRebase = false
    /// スタッシュの一覧だけを変えたのなら false。ほかの状態とは関係なく取り消せる
    let changesWorktree: Bool
    let backup: BackupFolder

    public var movesHead: Bool { before.head != after.head }
    /// リモートを書き換えた記録なら、そのブランチの名前（origin/main など）
    public var pushedBranch: String? { push?.target.name }
    /// リモートのブランチを消した記録か
    public var deletesRemoteBranch: Bool { push.map { $0.new == nil } ?? false }
    public var renamedBranch: (from: String, to: String)? { refs?.rename }
    /// ブランチの切り替えや、ブランチ・Worktree の増減を含むか
    public var changesRefs: Bool { refs != nil }
    /// ブランチの削除を含むか
    public var deletesBranch: Bool { refs?.branch?.isAdded == false }
    /// 切り替えを伴うか
    public var switchesBranch: Bool { refs?.head != nil }
}

public enum UndoDirection: Sendable { case undo, redo }

extension GitClient {
    /// body の前後の状態を控える。何も変わらなければ nil を返す。
    /// paths には、body が作業ツリーで書き換えるファイルをすべて渡す。
    func recording(_ title: String, message: String? = nil, paths: Set<String> = [], in worktree: String,
                   _ body: () async throws -> Void) async throws -> UndoEntry? {
        try await recordingStash(title, message: message, paths: paths, in: worktree) {
            try await body()
            return nil
        }
    }

    /// recording と同じ。body は、増えた・減ったスタッシュを返す
    func recordingStash(_ title: String, message: String? = nil, paths: Set<String> = [], in worktree: String,
                        _ body: () async throws -> StashChange?) async throws -> UndoEntry? {
        let backup = try BackupFolder()
        let before = try await state(paths: paths, backup: backup, in: worktree)
        let stash: StashChange?
        do {
            stash = try await body()
        } catch {
            // 途中まで書き換えたファイルを残さない
            if !paths.isEmpty { try? await restore(before, in: worktree) }
            throw error
        }
        let after = try await state(paths: paths, backup: backup, in: worktree)
        let filesChanged = paths.contains { !Self.isSame(before.files[$0] ?? nil, after.files[$0] ?? nil) }
        let changesWorktree = before.head != after.head || before.indexDigest != after.indexDigest || filesChanged
        guard changesWorktree || stash != nil else { return nil }
        return UndoEntry(title: title, message: message, before: before, after: after, stash: stash,
                         changesWorktree: changesWorktree, backup: backup)
    }

    /// 操作を取り消す、またはやり直す。記録したあとに外で変わっていたら、何もせずに失敗する。
    public func apply(_ entry: UndoEntry, _ direction: UndoDirection, in worktree: String) async throws {
        if let push = entry.push { return try await apply(push, direction, in: worktree) }
        let changed = OperationError(String(localized: "Something changed after “\(entry.title)”. Nothing was done, so that no changes are lost.", bundle: #bundle))
        if let refs = entry.refs { return try await apply(refs, direction, orThrow: changed, in: worktree) }
        if entry.isRebase { return try await applyRebase(entry, direction, orThrow: changed, in: worktree) }
        // 取り消しで一覧に戻すスタッシュは今は無く、消すスタッシュは今もあるはず
        let addsStash = entry.stash.map { $0.isAdded == (direction == .redo) } ?? false
        if let stash = entry.stash?.stash, try await hasStash(stash, in: worktree) == addsStash { throw changed }
        if entry.changesWorktree { try await checkWorktree(entry, direction, orThrow: changed, in: worktree) }

        // 変更が必ずどちらかに残るよう、スタッシュは先に戻し、消すのは最後にする
        if let stash = entry.stash?.stash, addsStash { try await storeStash(stash, in: worktree) }
        if entry.changesWorktree {
            let (current, target) = direction == .undo ? (entry.after, entry.before) : (entry.before, entry.after)
            try await restore(target, in: worktree)
            try await moveHead(from: current.head, to: target.head, in: worktree)
        }
        if let stash = entry.stash?.stash, !addsStash { try await dropStash(sha: stash.sha, in: worktree) }
    }

    /// 作業ツリーとステージが、記録したときのままかを確かめる
    private func checkWorktree(_ entry: UndoEntry, _ direction: UndoDirection, orThrow error: OperationError,
                               in worktree: String) async throws {
        let current = direction == .undo ? entry.after : entry.before
        let now = try await state(paths: [], backup: nil, in: worktree)
        let filesMatch = current.files.allSatisfy { path, copy in
            let full = worktree + "/" + path
            guard Self.exists(full) else { return copy == nil }
            return copy.map { Self.isSame($0, URL(fileURLWithPath: full)) } ?? false
        }
        guard now.head == current.head, now.branch == current.branch, now.indexDigest == current.indexDigest, filesMatch else {
            throw error
        }
    }

    /// 取り消し（やり直し）で、プッシュ済みのコミットがブランチから外れるか
    public func removesPushedCommit(_ entry: UndoEntry, _ direction: UndoDirection, in worktree: String) async -> Bool {
        let (current, target) = direction == .undo ? (entry.after.head, entry.before.head) : (entry.before.head, entry.after.head)
        guard let current, current != target, await isPushed(current, in: worktree) else { return false }
        guard let target else { return true }
        return (try? await runner.run(["merge-base", "--is-ancestor", current, target], in: worktree)) == nil
    }

    /// リモートのどれかのブランチに含まれているか
    public func isPushed(_ sha: String, in worktree: String) async -> Bool {
        let found = try? await runner.run(["for-each-ref", "--count=1", "--contains", sha, "--format=x", "refs/remotes"], in: worktree)
        return found?.isEmpty == false
    }

    // MARK: 状態の控えと復元

    func currentState(in worktree: String) async throws -> RepositoryState {
        try await state(paths: [], backup: nil, in: worktree)
    }

    private func state(paths: Set<String>, backup: BackupFolder?, in worktree: String) async throws -> RepositoryState {
        let head = try? await line(["rev-parse", "-q", "--verify", "HEAD"], in: worktree)
        let branch = try? await line(["symbolic-ref", "-q", "HEAD"], in: worktree)
        // index はファイルの時刻なども含むので、同じかどうかはステージの中身で比べる
        let entries = try await runner.run(["ls-files", "--stage", "-z"], in: worktree)
        var indexCopy: URL?
        var files: [String: URL?] = [:]
        if let backup {
            let index = try await indexPath(in: worktree)
            if Self.exists(index) { indexCopy = try backup.copy(index) }
            for path in paths {
                let full = worktree + "/" + path
                files.updateValue(Self.exists(full) ? try backup.copy(full) : nil, forKey: path)
            }
        }
        return RepositoryState(head: head, branch: branch, indexDigest: Data(SHA256.hash(data: entries)),
                               indexCopy: indexCopy, files: files)
    }

    /// ファイルとステージの内容を戻す。HEAD は動かさない
    private func restore(_ state: RepositoryState, in worktree: String) async throws {
        for path in state.files.keys { try Self.checkReplaceable(path, in: worktree) }
        for (path, copy) in state.files {
            let full = worktree + "/" + path
            if Self.exists(full) { try FileManager.default.removeItem(atPath: full) }
            if let copy {
                try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent,
                                                        withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: copy, to: URL(fileURLWithPath: full))
            } else {
                Self.removeEmptyParents(of: path, in: worktree)
            }
        }
        try await restoreIndex(state.indexCopy, in: worktree)
    }

    /// 直前の HEAD を添えて、その間に動いていたら git に断ってもらう
    private func moveHead(from current: String?, to target: String?, in worktree: String) async throws {
        guard current != target else { return }
        if let target {
            // 空文字は「まだコミットが無いこと」の指定
            _ = try await runner.run(["update-ref", "-m", "tendril: undo/redo", "HEAD", target, current ?? ""], in: worktree)
        } else if let current {
            _ = try await runner.run(["update-ref", "-d", "HEAD", current], in: worktree)
        }
    }

    /// git と同じく index.lock を作ってから差し替える。更新時刻も控えのまま保つ（git が変更の検出に使うため）
    private func restoreIndex(_ copy: URL?, in worktree: String) async throws {
        let index = try await indexPath(in: worktree)
        guard let copy else {
            if Self.exists(index) { try FileManager.default.removeItem(atPath: index) }
            return
        }
        let lock = index + ".lock"
        guard !Self.exists(lock) else { throw OperationError(String(localized: "Another git operation is running. Try again when it finishes.", bundle: #bundle)) }
        try FileManager.default.copyItem(at: copy, to: URL(fileURLWithPath: lock))
        guard rename(lock, index) == 0 else {
            try? FileManager.default.removeItem(atPath: lock)
            throw OperationError(String(localized: "Couldn’t restore the staged changes.", bundle: #bundle))
        }
    }

    private func indexPath(in worktree: String) async throws -> String {
        try await line(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: worktree)
    }

    func line(_ arguments: [String], in worktree: String) async throws -> String {
        var data = try await runner.run(arguments, in: worktree)
        if data.last == UInt8(ascii: "\n") { data.removeLast() }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: ファイル

    /// リンク切れのシンボリックリンクも「ある」とみなす
    static func exists(_ path: String) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    private static func isSame(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return FileManager.default.contentsEqual(atPath: a.path, andPath: b.path)
    }

    /// 同じ名前のフォルダや、フォルダのあった場所にできたファイルを、巻き込んで消さないようにする
    static func checkReplaceable(_ path: String, in worktree: String) throws {
        func type(_ path: String) -> FileAttributeType? {
            (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
        }
        var parent = (path as NSString).deletingLastPathComponent
        var blocked = type(worktree + "/" + path) == .typeDirectory
        while !parent.isEmpty, !blocked {
            if let found = type(worktree + "/" + parent), found != .typeDirectory { blocked = true }
            parent = (parent as NSString).deletingLastPathComponent
        }
        if blocked { throw OperationError(String(localized: "Another file or folder is at “\(path)”.", bundle: #bundle)) }
    }

    /// git と同じく、空になったフォルダは残さない。rmdir は空のときだけ成功する
    static func removeEmptyParents(of path: String, in worktree: String) {
        var parent = (path as NSString).deletingLastPathComponent
        while !parent.isEmpty, rmdir(worktree + "/" + parent) == 0 {
            parent = (parent as NSString).deletingLastPathComponent
        }
    }
}
