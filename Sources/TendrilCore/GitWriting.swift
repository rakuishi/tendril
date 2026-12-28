import Foundation

public enum LineOperation: Sendable { case stage, unstage, discard }

/// 書き込みの操作。どれも、取り消すための記録を返す（何も変わらなければ nil）。
extension GitClient {
    // MARK: ステージ

    public func stage(_ files: [WorkingFile], in worktree: String) async throws -> UndoEntry? {
        try await recording("Stage", in: worktree) {
            try await updateIndex(["add", "-A"], files.compactMap(\.unstaged), in: worktree)
        }
    }

    /// 作業ツリーの内容には触らず、ステージだけを取り消す。最初のコミットの前でも使える。
    public func unstage(_ files: [WorkingFile], in worktree: String) async throws -> UndoEntry? {
        try await recording("Unstage", in: worktree) {
            try await updateIndex(["reset", "-q"], files.compactMap(\.staged), in: worktree)
        }
    }

    /// 渡すのは、操作で動かす側の変更だけにする。ステージ済みの名前変更の元のパスは、もうどこにも無く、git add が失敗する
    func updateIndex(_ command: [String], _ changes: [FileChange], in worktree: String) async throws {
        // 名前の変更では、元のパスも一緒に操作する
        let paths = Set(changes.flatMap { [$0.oldPath, $0.path].compactMap { $0 } })
        // パスを渡さないと全ファイルが対象になるので、空なら何もしない
        guard !paths.isEmpty else { return }
        _ = try await runner.run(command + ["--pathspec-from-file=-", "--pathspec-file-nul"],
                                 input: Self.list(paths), in: worktree)
    }

    private static func list(_ paths: some Sequence<String>) -> Data { Data(paths.joined(separator: "\0").utf8) }

    // MARK: コミット

    /// メッセージは入力どおりに使う（# で始まる行も残す）。フックと署名は git の設定に従う。
    public func commit(message: String, amend: Bool = false, in worktree: String) async throws -> UndoEntry? {
        // マージなどの途中の状態は、コミットすると消えて元に戻せない
        let isInterrupted = await isOperationInProgress(in: worktree)
        let entry = try await recording(amend ? "Amend" : "Commit", message: amend ? nil : message, in: worktree) {
            _ = try await runner.run(["commit", "-q"] + (amend ? ["--amend"] : []) + ["-F", "-"],
                                     input: Data(message.utf8), in: worktree)
        }
        return isInterrupted ? nil : entry
    }

    public func headMessage(in worktree: String) async throws -> String {
        try await line(["log", "-1", "--no-show-signature", "--format=%B"], in: worktree)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func checkNoOperationInProgress(in worktree: String) async throws {
        if await isOperationInProgress(in: worktree) {
            throw OperationError(String(localized: "Another Git operation is in progress. Finish it first.", bundle: #bundle))
        }
    }

    func isOperationInProgress(in worktree: String) async -> Bool {
        guard let gitDir = try? await line(["rev-parse", "--path-format=absolute", "--git-dir"], in: worktree) else { return false }
        return ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply", "sequencer/todo"]
            .contains { Self.exists(gitDir + "/" + $0) }
    }

    // MARK: 破棄

    /// ファイルを最後のコミットの状態に戻す（ステージ済みの変更も含む）。新しいファイルは消す。
    public func discard(_ files: [WorkingFile], in worktree: String) async throws -> UndoEntry? {
        var tracked: Set<String> = [], restored: Set<String> = [], removed: Set<String> = []
        for file in files where file.canToggle {
            for change in file.changes where change.kind != .untracked {
                tracked.formUnion([change.oldPath, change.path].compactMap { $0 })
            }
            if [.added, .renamed, .copied, .untracked].contains(file.change.kind) {
                removed.insert(file.path)
            } else {
                restored.insert(file.path)
            }
            // 元の名前のファイルを戻す。同じ名前で作り直されたものがあれば、それは別の変更なので触らない
            for change in file.changes where change.kind == .renamed {
                if let old = change.oldPath, !Self.exists(worktree + "/" + old) { restored.insert(old) }
            }
        }
        let paths = restored.union(removed)
        guard !paths.isEmpty else { return nil }
        for path in paths { try Self.checkReplaceable(path, in: worktree) }
        return try await recording(String(localized: "Discard Changes", bundle: #bundle), paths: paths, in: worktree) {
            if !tracked.isEmpty {
                _ = try await runner.run(["reset", "-q", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                         input: Self.list(tracked), in: worktree)
            }
            try await checkoutFromIndex(restored, in: worktree)
            for path in removed where Self.exists(worktree + "/" + path) {
                try FileManager.default.removeItem(atPath: worktree + "/" + path)
                Self.removeEmptyParents(of: path, in: worktree)
            }
        }
    }

    private func checkoutFromIndex(_ paths: Set<String>, in worktree: String) async throws {
        guard !paths.isEmpty else { return }
        _ = try await runner.run(["checkout-index", "-f", "-u", "-q", "-z", "--stdin"], input: Self.list(paths), in: worktree)
    }

    // MARK: 行・ハンク単位

    /// 行・ハンク単位の操作ができる変更か（新しいファイルと競合中のものは、ファイル単位だけ）
    public static func supportsLines(_ file: FileChange) -> Bool {
        switch file.kind {
        case .modified, .added, .deleted, .renamed, .copied: true
        case .typeChanged, .untracked, .conflicted: false
        }
    }

    /// 選んだ行だけを、ステージする・ステージを解除する・破棄する。
    /// パッチを当てるのではなく、選んだ行を反映した全文を作って置き換える。
    public func apply(_ operation: LineOperation, lines selected: [DiffLine], of file: FileChange,
                      in worktree: String) async throws -> UndoEntry? {
        let selected = selected.filter { $0.kind == .added || $0.kind == .removed }
        guard !selected.isEmpty, Self.supportsLines(file) else { return nil }
        guard (operation == .unstage) == (file.source == .staged) else { return nil }

        // 全行を含む差分を読み直し、画面に出ていたものと同じかを確かめる
        let paths = [file.oldPath, file.path].compactMap { $0 }
        let patch = try await runner.run(
            ["diff"] + (operation == .unstage ? ["--cached"] : []) + Self.diffOptions + ["-U100000000", "--"] + paths, in: worktree)
        let all = Parsers.rawLines(patch)
        let changes = Dictionary(all.filter { $0.line.kind != .context }.map { (Key($0.line), $0.line.text) }) { first, _ in first }
        guard selected.allSatisfy({ changes[Key($0)] == $0.text }) else {
            throw OperationError(String(localized: "The file has changed. Check the new diff, then try again.", bundle: #bundle))
        }
        let keys = Set(selected.map(Key.init))
        let isWhole = keys.count == changes.count && file.oldPath == nil

        let title = switch operation {
        case .stage: String(localized: "Stage Lines", bundle: #bundle)
        case .unstage: String(localized: "Unstage Lines", bundle: #bundle)
        case .discard: String(localized: "Discard Lines", bundle: #bundle)
        }
        if operation == .discard { try Self.checkReplaceable(file.path, in: worktree) }
        return try await recording(title, paths: operation == .discard ? [file.path] : [], in: worktree) {
            // 全部選んだときは、ファイルの追加・削除や権限の変更も一緒に扱う
            if isWhole {
                switch operation {
                case .stage: return try await updateIndex(["add", "-A"], [file], in: worktree)
                case .unstage: return try await updateIndex(["reset", "-q"], [file], in: worktree)
                case .discard: return try await checkoutFromIndex([file.path], in: worktree)
                }
            }
            let mode = try await fileMode(of: file.path, in: worktree)
            guard mode.hasPrefix("100") else { throw OperationError(String(localized: "This kind of file can’t be changed line by line.", bundle: #bundle)) }
            let content = Self.content(all, selected: keys, reverting: operation != .stage)
            let blob = try await runner.run(["hash-object", "-w", "--stdin"], input: content, in: worktree)
            let sha = String(decoding: blob, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if operation == .discard {
                // 改行コードの変換などを、git の設定どおりにかけてから書く。上書きなので権限はそのまま残る
                let data = try await runner.run(["cat-file", "--filters", "--path=\(file.path)", sha], in: worktree)
                let url = URL(fileURLWithPath: worktree + "/" + file.path)
                let isNew = !Self.exists(url.path)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url)
                if isNew, mode == "100755" {
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                }
            } else {
                _ = try await runner.run(["update-index", "-z", "--index-info"],
                                         input: Data("\(mode) \(sha)\t\(file.path)\0".utf8), in: worktree)
            }
        }
    }

    /// 追加された行は新しい側、削除された行は元の側の行番号で見分ける
    private struct Key: Hashable {
        let isAdded: Bool, number: Int?
        init(_ line: DiffLine) {
            isAdded = line.kind == .added
            number = isAdded ? line.newNumber : line.oldNumber
        }
    }

    /// reverting が false なら元の側に選んだ変更を足し、true なら新しい側から選んだ変更を取り除く
    private static func content(_ lines: [Parsers.RawLine], selected: Set<Key>, reverting: Bool) -> Data {
        let kept = lines.filter { raw in
            switch raw.line.kind {
            case .added: selected.contains(Key(raw.line)) != reverting
            case .removed: selected.contains(Key(raw.line)) == reverting
            default: true
            }
        }
        var result = Data()
        for (i, raw) in kept.enumerated() {
            result.append(raw.bytes)
            // 末尾に改行の無い行でも、後ろに行が続くなら改行が要る
            if !(raw.lacksNewline && i == kept.count - 1) { result.append(UInt8(ascii: "\n")) }
        }
        return result
    }

    /// ステージ済みの削除では index に無いので、最後のコミットから調べる
    private func fileMode(of path: String, in worktree: String) async throws -> String {
        var entry = try await runner.run(["ls-files", "--stage", "-z", "--", path], in: worktree)
        if entry.isEmpty { entry = try await runner.run(["ls-tree", "-z", "HEAD", "--", path], in: worktree) }
        return String(decoding: entry.prefix(6), as: UTF8.self)
    }
}

extension Parsers {
    struct RawLine {
        let line: DiffLine
        /// 改行を除いた、元のままの中身
        let bytes: Data
        var lacksNewline = false
    }

    /// 1 ファイル分の差分を、中身を変えずに行へ分ける
    static func rawLines(_ patch: Data) -> [RawLine] {
        var result: [RawLine] = []
        var oldNo = 0, newNo = 0, oldLeft = 0, newLeft = 0
        for raw in patch.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            if raw.first == UInt8(ascii: "\\") {
                if !result.isEmpty { result[result.count - 1].lacksNewline = true }
                continue
            }
            guard oldLeft > 0 || newLeft > 0 else {
                if raw.starts(with: Data("@@ ".utf8)), let header = hunkHeader(String(decoding: raw, as: UTF8.self)) {
                    (oldNo, oldLeft, newNo, newLeft) = header
                }
                continue
            }
            let bytes = Data(raw.dropFirst()), text = displayText(bytes)
            switch raw.first {
            case UInt8(ascii: "+"):
                result.append(RawLine(line: DiffLine(kind: .added, newNumber: newNo, text: text), bytes: bytes))
                newNo += 1; newLeft -= 1
            case UInt8(ascii: "-"):
                result.append(RawLine(line: DiffLine(kind: .removed, oldNumber: oldNo, text: text), bytes: bytes))
                oldNo += 1; oldLeft -= 1
            default:
                result.append(RawLine(line: DiffLine(kind: .context, oldNumber: oldNo, newNumber: newNo, text: text), bytes: bytes))
                oldNo += 1; newNo += 1; oldLeft -= 1; newLeft -= 1
            }
        }
        return result
    }
}
