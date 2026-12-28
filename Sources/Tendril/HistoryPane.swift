import SwiftUI
import TendrilCore

/// ③ 履歴。Changes を選んでいるときは変更ファイルの一覧
struct HistoryPane: View {
    @Environment(AppModel.self) private var model

    /// Stash の中身は、ブランチの始点にしない
    private var canBranch: Bool { if case .ref = model.sidebarItem { true } else { false } }

    var body: some View {
        if model.worktree == nil {
            EmptyLabel(String(localized: "Select a workspace"))
        } else if model.sidebarItem == .changes {
            ChangesList()
        } else {
            CommitTable(commits: model.commits, graph: model.graph, remoteOnly: model.remoteOnly, unpushed: model.unpushed, labels: model.refs.labels, selection: model.commitSHA,
                        avatarVersion: AvatarStore.shared.version, canBranch: canBranch,
                        onDrag: { model.dragged = $0.isEmpty ? nil : .commits($0) },
                        onNewBranch: { model.dropOnBranches(.commits([$0])) },
                        canFixup: { model.canFixup($0) }, onFixup: { model.startFixup($0) },
                        revertItem: { model.revertItem(for: $0) },
                        onSelect: { model.select(commit: $0) }, onReachEnd: { model.loadMoreCommits() })
                .overlay { if model.commits.isEmpty && model.isLoadingCommits { ProgressView() } }
        }
    }
}

/// 変更ファイルの一覧。チェックが入っているものが、次のコミットに入る（ステージ済み）
private struct ChangesList: View {
    @Environment(AppModel.self) private var model
    @Environment(\.sidebarRowSize) private var rowSize

    var body: some View {
        let files = model.files, metrics = SidebarMetrics(rowSize)
        VStack(spacing: 0) {
            // 途中で止まっている間は、Continue が元のメッセージでコミットする。Merge だけは、ここからコミットして終わらせる
            if [nil, .merge].contains(model.status.operation?.kind) {
                CommitBox()
                Divider()
            }
            if !files.isEmpty {
                HStack(spacing: 8) {
                    StageCheckbox(files: files.filter(\.canCheck), label: String(localized: "Stage all files"))
                    Text("\(files.count { $0.staged != nil }) of \(files.count) staged").foregroundStyle(.secondary)
                    Spacer()
                }
                .font(metrics.detail)
                .padding(.horizontal, 16).frame(height: 32)
                Divider()
            }
            List(selection: Binding(get: { model.selectedPaths }, set: { model.select(files: $0) })) {
                ForEach(files) { file in
                    HStack(spacing: 8) {
                        StageCheckbox(files: [file], label: String(localized: "Stage \(file.path)"))
                            .disabled(!file.canCheck)
                            .help(file.canToggle ? "" : file.isConflicted ? String(localized: "Fix the file, then select this to mark it as resolved")
                                : String(localized: "Nested repositories can’t be staged here"))
                        FileRow(file: file.change, markFont: metrics.detail).font(metrics.text)
                    }
                    .listRowSeparator(.hidden)
                    // エディタやターミナルへ渡す。選んでいる行をつかんだら、選んでいるファイル全部になる
                    .itemProvider { model.dragProvider(for: file) }
                }
            }
            // 場所を切り替えたら、一番上から見せる
            .id(model.worktreePath)
            // 選んでいる行の上なら、選んでいるファイル全部が渡ってくる
            .contextMenu(forSelectionType: String.self) { paths in
                let selected = files.filter { paths.contains($0.path) }, targets = selected.filter(\.canToggle)
                if !targets.isEmpty {
                    Button(targets.contains { $0.unstaged != nil } ? "Stage" : "Unstage") { model.toggle(targets) }
                }
                if let first = selected.first {
                    Button("Show in Finder") { if let root = model.worktreePath { model.revealInFinder(root + "/" + first.path) } }
                }
                if !targets.isEmpty {
                    Divider()
                    DestructiveMenuButton("Discard Changes…") { model.confirmDiscard(targets) }
                }
            } primaryAction: { paths in  // ダブルクリック
                model.openFiles(files.filter { paths.contains($0.path) })
            }
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard !press.modifiers.contains(.command) else { return .ignored }
                model.toggleSelectedFiles()
                return .handled
            }
            .onKeyPress(keys: [.upArrow], phases: .down) { press in
                // 一番上の行でもう一度 ↑ を押したら、コミットの入力欄へ移る
                guard press.modifiers.isDisjoint(with: [.shift, .command, .option, .control]),
                      model.selectedPaths.count <= 1, model.filePath == model.files.first?.path else { return .ignored }
                PaneController.current?.focusMessage(.subject)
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
    var markFont = Font.subheadline
    @State private var isNameCut = false
    @State private var isFolderCut = false

    private var mark: (String, NSColor, String) {
        switch file.kind {
        case .added: ("A", Palette.added, String(localized: "Added"))
        case .untracked: ("?", Palette.untracked, String(localized: "Untracked"))
        case .modified: ("M", Palette.modified, String(localized: "Modified"))
        case .typeChanged: ("T", Palette.modified, String(localized: "Type changed"))
        case .deleted: ("D", Palette.removed, String(localized: "Deleted"))
        case .renamed: ("R", Palette.renamed, String(localized: "Renamed"))
        case .copied: ("C", Palette.renamed, String(localized: "Copied"))
        case .conflicted: ("!", Palette.removed, String(localized: "Conflicted"))
        }
    }

    /// 中にある別の Git リポジトリは、末尾の / を残してフォルダだとわかるようにする
    private var name: String { (file.path as NSString).lastPathComponent + (file.path.hasSuffix("/") ? "/" : "") }
    private var folder: String { (file.path as NSString).deletingLastPathComponent }

    var body: some View {
        HStack(spacing: 6) {
            Text(mark.0).font(markFont.monospaced().bold()).foregroundStyle(Color(nsColor: mark.1)).frame(width: 14)
                .accessibilityLabel(mark.2)
            // 見分けたいのはファイル名なので先に出し、フォルダは薄く添える。狭いときはフォルダから省く
            Text(verbatim: name).fontWeight(.medium).reportsCut($isNameCut).truncationMode(.middle).layoutPriority(1)
            if !folder.isEmpty { Text(verbatim: folder).foregroundStyle(.secondary).reportsCut($isFolderCut).truncationMode(.middle) }
        }
        .help(file.oldPath.map { "\($0) → \(file.path)" } ?? (isNameCut || isFolderCut ? file.path : ""))
    }
}
