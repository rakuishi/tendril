import SwiftUI
import TendrilCore

/// ④ コミットの内容（メッセージ・まとめ・全ファイルの差分）。Changes では選んだファイルの差分
struct DiffPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.sidebarItem == .changes {
            if let file = model.file {
                DetailTable(rows: workingCopyRows(), contentID: "\(model.worktreePath ?? ""):\(file.path)") { model.perform($0) }
            } else {
                Color.clear
            }
        } else if let commit = model.commit {
            DetailTable(rows: commitRows(commit), contentID: commit.sha, avatarVersion: AvatarStore.shared.version)
        } else {
            Color.clear
        }
    }

    /// 一部だけステージしたファイルは、ステージ済みと未ステージの差分を続けて見せる
    private func workingCopyRows() -> [DetailRow] {
        let diffs = model.fileDiffs ?? []
        return diffs.flatMap { entry -> [DetailRow] in
            let label = diffs.count < 2 ? nil : entry.file.source == .staged ? String(localized: "Staged") : String(localized: "Unstaged")
            return [.file(entry.file, added: entry.added, removed: entry.removed, label: label)] + rows(entry.diff)
        }
    }

    private func commitRows(_ commit: Commit) -> [DetailRow] {
        guard let details = model.details else { return [.message(commit)] }
        let added = details.compactMap(\.added).reduce(0, +), removed = details.compactMap(\.removed).reduce(0, +)
        return [.message(commit), .summary(files: details.count, added: added, removed: removed)]
            + details.flatMap { [.file($0.file, added: $0.added, removed: $0.removed)] + rows($0.diff) }
    }

    private func rows(_ diff: FileDiff) -> [DetailRow] {
        switch diff {
        case .text(let lines): lines.map { .line($0) }
        case .image(let old, let new): [.image(old: old, new: new)]
        case .message(let text): [.note(text)]
        }
    }
}
