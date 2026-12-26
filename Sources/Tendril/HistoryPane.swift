import SwiftUI
import TendrilCore

/// ③ 履歴。Working Copy を選んでいるときは変更ファイルの一覧
struct HistoryPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.worktree == nil {
            EmptyLabel(String(localized: "Select a workspace"))
        } else if model.sidebarItem == .workingCopy {
            WorkingCopyList()
        } else {
            CommitTable(commits: model.commits, graph: model.graph, labels: model.refs.labels, selection: model.commitSHA,
                        avatarVersion: AvatarStore.shared.version,
                        onSelect: { model.select(commit: $0) }, onReachEnd: { model.loadMoreCommits() })
                .overlay { if model.commits.isEmpty && model.isLoadingCommits { ProgressView() } }
        }
    }
}

/// 変更ファイルの一覧。チェックが入っているものが、次のコミットに入る（ステージ済み）
private struct WorkingCopyList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let files = model.files
        VStack(spacing: 0) {
            if !files.isEmpty {
                HStack(spacing: 8) {
                    StageCheckbox(files: files.filter(\.canToggle), label: String(localized: "Stage all files"))
                    Text("\(files.count { $0.staged != nil }) of \(files.count) staged").foregroundStyle(.secondary)
                    Spacer()
                }
                .font(.callout)
                .padding(.horizontal, 16).frame(height: 32)
                Divider()
            }
            List(selection: Binding(get: { model.filePath }, set: { if let path = $0 { model.select(file: path) } })) {
                ForEach(files) { file in
                    HStack(spacing: 8) {
                        StageCheckbox(files: [file], label: String(localized: "Stage \(file.path)"))
                            .disabled(!file.canToggle)
                            .help(file.canToggle ? "" : String(localized: "Conflicted files and nested repositories can’t be staged here"))
                        FileRow(file: file.change)
                    }
                    .listRowSeparator(.hidden)
                }
            }
            .onKeyPress(.space) {
                model.toggleSelectedFile()
                return .handled
            }
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                PaneController.current?.focusPane(press.key == .leftArrow ? 1 : 3)
                return .handled
            }
            .overlay { if files.isEmpty && !model.status.isDirty { EmptyLabel(String(localized: "No changes")) } }
        }
    }
}

/// チェックあり＝すべてステージ済み、横線＝一部だけステージ済み
private struct StageCheckbox: View {
    @Environment(AppModel.self) private var model
    let files: [WorkingFile]
    let label: String

    private var sources: [Bool] {
        let hasStaged = files.contains { $0.staged != nil }
        let hasUnstaged = files.contains { $0.unstaged != nil }
        return hasStaged && hasUnstaged ? [true, false] : [hasStaged]
    }

    var body: some View {
        // 横線の状態で押すと SwiftUI は全部に同じ値を入れるので、最初の 1 つだけを操作に使う
        let bindings = sources.enumerated().map { index, value in
            Binding(get: { value }, set: { if index == 0 { model.setStaged($0, files) } })
        }
        Toggle(sources: bindings, isOn: \.self) { Text(label) }
            .toggleStyle(.checkbox).labelsHidden()
    }
}

struct FileRow: View {
    let file: FileChange

    private var mark: (String, NSColor, String) {
        switch file.kind {
        case .added: ("A", Palette.added, String(localized: "Added"))
        case .untracked: ("?", Palette.added, String(localized: "Untracked"))
        case .modified: ("M", Palette.modified, String(localized: "Modified"))
        case .typeChanged: ("T", Palette.modified, String(localized: "Type changed"))
        case .deleted: ("D", Palette.removed, String(localized: "Deleted"))
        case .renamed: ("R", Palette.renamed, String(localized: "Renamed"))
        case .copied: ("C", Palette.renamed, String(localized: "Copied"))
        case .conflicted: ("!", Palette.removed, String(localized: "Conflicted"))
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(mark.0).font(.subheadline.monospaced().bold()).foregroundStyle(Color(nsColor: mark.1)).frame(width: 14)
                .accessibilityLabel(mark.2)
            Text(file.path).lineLimit(1).truncationMode(.head)
        }
        .help(file.oldPath.map { "\($0) → \(file.path)" } ?? file.path)
    }
}
