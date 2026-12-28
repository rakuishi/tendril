import Foundation

/// 機械向けの git 出力の解析。
/// Swift の文字列では CRLF が 1 文字になるため、行の分割は必ずバイト単位で行う。
enum Parsers {
    static func fields(_ data: Data, separator: UInt8 = 0) -> [String] {
        var parts = data.split(separator: separator, omittingEmptySubsequences: false)
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }

    // MARK: git worktree list --porcelain -z

    static func worktrees(_ data: Data) -> [Worktree] {
        var result: [Worktree] = []
        var path: String?, head: String?, branch: String?
        var bare = false, prunable = false

        func flush() {
            if let path {
                result.append(Worktree(path: path, head: head, branch: branch,
                                       isMain: result.isEmpty, isBare: bare, isMissing: prunable))
            }
            path = nil; head = nil; branch = nil; bare = false; prunable = false
        }
        for field in fields(data) {
            if field.isEmpty { flush(); continue }
            let pair = field.split(separator: " ", maxSplits: 1).map(String.init)
            let value = pair.count > 1 ? pair[1] : ""
            switch pair[0] {
            case "worktree": path = value
            case "HEAD": head = value.allSatisfy { $0 == "0" } ? nil : value
            case "branch": branch = value.removingPrefix("refs/heads/")
            case "bare": bare = true
            case "prunable": prunable = true
            default: break
            }
        }
        flush()
        return result
    }

    // MARK: git status --porcelain=v2 --branch -z

    static func status(_ data: Data) -> WorkingStatus {
        var status = WorkingStatus()
        let items = fields(data)
        var i = 0
        while i < items.count {
            let item = items[i]
            i += 1
            switch item.first {
            case "#":
                let parts = item.split(separator: " ").map(String.init)
                guard parts.count >= 3 else { continue }
                switch parts[1] {
                case "branch.oid": status.head = parts[2] == "(initial)" ? nil : parts[2]
                case "branch.head": status.branch = parts[2] == "(detached)" ? nil : parts[2]
                case "branch.upstream": status.upstream = parts[2]
                case "branch.ab" where parts.count >= 4:
                    status.ahead = Int(parts[2].dropFirst()) ?? 0
                    status.behind = Int(parts[3].dropFirst()) ?? 0
                default: break
                }
            case "1":
                let parts = item.split(separator: " ", maxSplits: 8).map(String.init)
                guard parts.count == 9 else { continue }
                append(xy: parts[1], path: parts[8], oldPath: nil, to: &status)
            case "2":
                let parts = item.split(separator: " ", maxSplits: 9).map(String.init)
                guard parts.count == 10, i < items.count else { continue }
                let oldPath = items[i]
                i += 1
                append(xy: parts[1], path: parts[9], oldPath: oldPath, to: &status)
            case "u":
                let parts = item.split(separator: " ", maxSplits: 10).map(String.init)
                guard parts.count == 11 else { continue }
                status.unstaged.append(FileChange(path: parts[10], kind: .conflicted, source: .unstaged))
            case "?":
                status.unstaged.append(FileChange(path: String(item.dropFirst(2)), kind: .untracked, source: .unstaged))
            default: break
            }
        }
        return status
    }

    private static func append(xy: String, path: String, oldPath: String?, to status: inout WorkingStatus) {
        func change(_ code: Character, _ source: FileChange.Source) -> FileChange? {
            guard code != ".", let kind = FileChange.Kind(rawValue: String(code)) else { return nil }
            let renamed = kind == .renamed || kind == .copied
            return FileChange(path: path, oldPath: renamed ? oldPath : nil, kind: kind, source: source)
        }
        if let x = xy.first, let file = change(x, .staged) { status.staged.append(file) }
        if let y = xy.last, let file = change(y, .unstaged) { status.unstaged.append(file) }
    }

    // MARK: git for-each-ref

    static let refFormat = ["%(refname)", "%(objectname)", "%(*objectname)", "%(HEAD)", "%(upstream:short)",
                            "%(upstream:track,nobracket)", "%(worktreepath)", "%(symref)",
                            "%(objecttype)", "%(*objecttype)", "%(creatordate:unix)", "%(contents:subject)"].joined(separator: "%00")

    static func refs(_ data: Data) -> RefSnapshot {
        var snapshot = RefSnapshot()
        for line in data.split(separator: UInt8(ascii: "\n")) {
            let f = line.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard f.count == 12 else { continue }
            let ref = f[0]
            if !f[7].isEmpty {  // origin/HEAD などの別名は、一覧に出さない
                if ref.hasPrefix("refs/remotes/"), ref.hasSuffix("/HEAD"), f[7].hasPrefix(ref.dropLast(4)) {
                    snapshot.defaultBranches[String(ref.dropFirst("refs/remotes/".count).dropLast("/HEAD".count))] = String(f[7].dropFirst(ref.count - 4))
                }
                continue
            }
            let sha = f[2].isEmpty ? f[1] : f[2]  // 注釈付きタグは指している先のコミットを使う
            if ref.hasPrefix("refs/tags/") {
                snapshot.labels[sha, default: []].append(RefLabel(name: ref.removingPrefix("refs/tags/"), kind: .tag))
                // まれに、コミットではなくファイルなどを指すタグがある。履歴を出せないので、一覧には入れない
                let isAnnotated = f[8] == "tag"
                if (isAnnotated ? f[9] : f[8]) == "commit" {
                    snapshot.tags.append(Tag(refName: ref, name: ref.removingPrefix("refs/tags/"), sha: sha,
                                             date: Date(timeIntervalSince1970: Double(f[10]) ?? 0), message: isAnnotated ? f[11] : nil))
                }
                continue
            }
            let isLocal = ref.hasPrefix("refs/heads/")
            let track = tracking(f[5])
            let branch = Branch(
                refName: ref, name: ref.removingPrefix(isLocal ? "refs/heads/" : "refs/remotes/"), sha: sha,
                isHead: f[3] == "*", upstream: f[4].isEmpty ? nil : f[4],
                ahead: track.ahead, behind: track.behind, isUpstreamGone: f[5] == "gone",
                worktreePath: f[6].isEmpty ? nil : f[6])
            if isLocal { snapshot.locals.append(branch) } else { snapshot.remotes.append(branch) }
            snapshot.labels[sha, default: []].append(
                RefLabel(name: branch.name, kind: branch.isHead ? .head : (isLocal ? .local : .remote)))
        }
        // 同じ日時なら、v1.10 が v1.9 より上に来るようにする
        snapshot.tags.sort { $0.date != $1.date ? $0.date > $1.date : $0.name.compare($1.name, options: .numeric) == .orderedDescending }
        return snapshot
    }

    private static func tracking(_ text: String) -> (ahead: Int, behind: Int) {
        var ahead = 0, behind = 0
        for part in text.components(separatedBy: ", ") {
            let words = part.split(separator: " ")
            guard words.count == 2, let n = Int(words[1]) else { continue }
            if words[0] == "ahead" { ahead = n } else if words[0] == "behind" { behind = n }
        }
        return (ahead, behind)
    }

    // MARK: git log / git stash list

    static let logFormat = "%H%x1f%P%x1f%an%x1f%ae%x1f%at%x1f%s%x1f%b"

    static func commits(_ data: Data) -> [Commit] {
        fields(data).compactMap { record in
            let f = record.split(separator: "\u{1f}", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 7 else { return nil }
            return Commit(sha: f[0], parents: f[1].split(separator: " ").map(String.init), author: f[2], email: f[3],
                          date: Date(timeIntervalSince1970: TimeInterval(f[4]) ?? 0), subject: f[5],
                          body: f[6].trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static let stashFormat = "%H%x1f%ct%x1f%gs"

    static func stashes(_ data: Data) -> [Stash] {
        fields(data).enumerated().compactMap { index, record in
            let f = record.split(separator: "\u{1f}", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3 else { return nil }
            return Stash(index: index, sha: f[0], date: Date(timeIntervalSince1970: TimeInterval(f[1]) ?? 0), message: f[2])
        }
    }

    // MARK: git diff-tree --name-status -z

    static func nameStatus(_ data: Data, source: FileChange.Source) -> [FileChange] {
        let items = fields(data)
        var result: [FileChange] = []
        var i = 0
        while i + 1 < items.count {
            let kind = items[i].first.flatMap { FileChange.Kind(rawValue: String($0)) } ?? .modified
            if kind == .renamed || kind == .copied, i + 2 < items.count {
                result.append(FileChange(path: items[i + 2], oldPath: items[i + 1], kind: kind, source: source))
                i += 3
            } else {
                result.append(FileChange(path: items[i + 1], kind: kind, source: source))
                i += 2
            }
        }
        return result
    }

    // MARK: git diff-tree --numstat -z

    struct LineCount: Equatable { let added: Int?, removed: Int? }

    /// パス（名前の変更なら新しい方）→ 行数
    static func numstat(_ data: Data) -> [String: LineCount] {
        let items = fields(data)
        var result: [String: LineCount] = [:]
        var i = 0
        while i < items.count {
            let f = items[i].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            i += 1
            guard f.count == 3 else { continue }
            var path = f[2]
            if path.isEmpty, i + 1 < items.count {  // 名前の変更は、元の名前と新しい名前が後ろに続く
                path = items[i + 1]
                i += 2
            }
            result[path] = LineCount(added: Int(f[0]), removed: Int(f[1]))
        }
        return result
    }

    // MARK: 差分（unified 形式）

    /// 複数ファイルの差分を、ファイルごとに分ける。
    /// 特殊な文字で引用符が付いたパスは含めない（呼び出し側で個別に読む）。
    static func splitPatch(_ data: Data) -> [String: Data] {
        var result: [String: Data] = [:]
        var path: String?
        var start = data.startIndex
        var oldLeft = 0, newLeft = 0
        func flush(_ end: Data.Index) {
            if let path { result[path, default: Data()].append(data[start..<end]) }
        }
        for line in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            if oldLeft > 0 || newLeft > 0 {
                switch line.first {
                case UInt8(ascii: "+"): newLeft -= 1
                case UInt8(ascii: "-"): oldLeft -= 1
                case UInt8(ascii: "\\"): break
                default: oldLeft -= 1; newLeft -= 1
                }
                continue
            }
            if line.starts(with: Data("diff --git ".utf8)) {
                flush(line.startIndex)
                start = line.startIndex
                // 名前が同じなら "a/<path> b/<path>" なので、長さの半分がパスになる
                let rest = line.dropFirst(11)
                let length = (rest.count - 5) / 2
                path = nil
                if rest.count >= 7, rest.starts(with: Data("a/".utf8)), rest.count == length * 2 + 5,
                   rest.dropFirst(2).prefix(length) == rest.suffix(length) {
                    path = String(decoding: rest.suffix(length), as: UTF8.self)
                }
            } else if line.starts(with: Data("rename to ".utf8)) {
                let name = String(decoding: line.dropFirst(10), as: UTF8.self)
                path = name.hasPrefix("\"") ? nil : name
            } else if line.starts(with: Data("@@ ".utf8)),
                      let header = hunkHeader(String(decoding: line, as: UTF8.self)) {
                (oldLeft, newLeft) = (header.1, header.3)
            }
        }
        flush(data.endIndex)
        return result
    }

    static let maxDiffLines = 20_000
    static let maxLineBytes = 4_000

    static func displayText(_ bytes: Data) -> String {
        var line = bytes
        if line.last == UInt8(ascii: "\r") { line = line.dropLast() }
        let cut = line.count > maxLineBytes
        let text = String(decoding: cut ? line.prefix(maxLineBytes) : line, as: UTF8.self)
            .replacingOccurrences(of: "\t", with: "    ")
        return cut ? text + " " + String(localized: "… (long line truncated)", bundle: #bundle) : text
    }

    static func patch(_ data: Data) -> FileDiff {
        var lines: [DiffLine] = []
        var oldNo = 0, newNo = 0, oldLeft = 0, newLeft = 0
        var isBinary = false, notes: [String] = []

        for raw in data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            if lines.count >= maxDiffLines {
                lines.append(DiffLine(kind: .note, text: String(localized: "Large diff: showing the first \(maxDiffLines) lines", bundle: #bundle)))
                break
            }
            // ハンクの中かどうかは、見出しに書かれた行数で判断する（"--- " で始まる本文と区別するため）
            if oldLeft > 0 || newLeft > 0 {
                let text = displayText(raw.dropFirst())
                switch raw.first {
                case UInt8(ascii: "+"):
                    lines.append(DiffLine(kind: .added, newNumber: newNo, text: text))
                    newNo += 1; newLeft -= 1
                case UInt8(ascii: "-"):
                    lines.append(DiffLine(kind: .removed, oldNumber: oldNo, text: text))
                    oldNo += 1; oldLeft -= 1
                case UInt8(ascii: "\\"):
                    lines.append(DiffLine(kind: .note, text: String(localized: "No newline at end of file", bundle: #bundle)))
                default:
                    lines.append(DiffLine(kind: .context, oldNumber: oldNo, newNumber: newNo, text: text))
                    oldNo += 1; newNo += 1; oldLeft -= 1; newLeft -= 1
                }
                continue
            }
            if raw.first == UInt8(ascii: "\\") {
                lines.append(DiffLine(kind: .note, text: String(localized: "No newline at end of file", bundle: #bundle)))
                continue
            }
            let text = displayText(raw)
            if text.hasPrefix("@@ "), let header = hunkHeader(text) {
                (oldNo, oldLeft, newNo, newLeft) = header
                lines.append(DiffLine(kind: .hunk, text: text))
            } else if text.hasPrefix("Binary files ") {
                isBinary = true
            } else if text.hasPrefix("old mode ") || text.hasPrefix("new mode ") {
                notes.append(text)
            } else if text.hasPrefix("rename from ") || text.hasPrefix("rename to ") {
                notes.append(text)
            }
        }
        if !lines.isEmpty { return .text(lines) }
        if isBinary { return .message(String(localized: "Binary file", bundle: #bundle)) }
        if !notes.isEmpty { return .message(String(localized: "No content changes", bundle: #bundle) + "\n" + notes.joined(separator: "\n")) }
        return .message(String(localized: "No diff to display", bundle: #bundle))
    }

    static func hunkHeader(_ text: String) -> (Int, Int, Int, Int)? {
        let parts = text.split(separator: " ")
        guard parts.count >= 4, parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func range(_ s: Substring) -> (Int, Int)? {
            let n = s.dropFirst().split(separator: ",").compactMap { Int($0) }
            guard let start = n.first else { return nil }
            return (start, n.count > 1 ? n[1] : 1)
        }
        guard let old = range(parts[1]), let new = range(parts[2]) else { return nil }
        return (old.0, old.1, new.0, new.1)
    }
}

extension String {
    func removingPrefix(_ prefix: String) -> String {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : self
    }
}
