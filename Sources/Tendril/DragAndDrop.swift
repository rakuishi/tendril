import SwiftUI
import TendrilCore

extension AppModel {
    /// ほかのアプリへ渡すファイル。消したファイルは渡せない
    func dragProvider(for file: WorkingFile) -> NSItemProvider? {
        // 前にやめたブランチのドラッグが残っていると、②に落としたときに取り違える
        dragged = nil
        guard let root = worktreePath else { return nil }
        let url = URL(fileURLWithPath: root + "/" + file.path)
        return FileManager.default.fileExists(atPath: url.path) ? NSItemProvider(object: url as NSURL) : nil
    }
}

/// ブランチとコミットのドラッグ。アプリの中だけで使うので、中身は受け渡さずに AppModel に置く
extension View {
    func draggable(branch: Branch, model: AppModel) -> some View {
        onDrag {
            model.dragged = .branch(branch)
            return NSItemProvider(object: branch.name as NSString)
        } preview: {
            Label { Text(verbatim: branch.name) } icon: { Image(icon: branch.isRemote ? "cloud" : "git.branch") }
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// 落とせるものが上に来たら、枠を出す
    func dropTarget(model: AppModel, isEnabled: Bool = true, accepts: @escaping (DragItem) -> Bool = { _ in true },
                    perform: @escaping (DragItem) -> Void) -> some View {
        modifier(DropTarget(model: model, isEnabled: isEnabled, accepts: accepts, perform: perform))
    }
}

private struct DropTarget: ViewModifier {
    let model: AppModel
    let isEnabled: Bool
    let accepts: (DragItem) -> Bool
    let perform: (DragItem) -> Void
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .background(isTargeted ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay { if isTargeted { RoundedRectangle(cornerRadius: 6).strokeBorder(Color.accentColor, lineWidth: 2) } }
            .onDrop(of: [.text], delegate: Delegate(target: self, isTargeted: $isTargeted))
    }

    private struct Delegate: DropDelegate {
        let target: DropTarget
        @Binding var isTargeted: Bool

        func validateDrop(info: DropInfo) -> Bool { target.isEnabled && target.model.dragged.map(target.accepts) == true }
        func dropEntered(info: DropInfo) { isTargeted = true }
        func dropExited(info: DropInfo) { isTargeted = false }
        func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
        func performDrop(info: DropInfo) -> Bool {
            isTargeted = false
            guard let item = target.model.dragged else { return false }
            target.model.dragged = nil
            target.perform(item)
            return true
        }
    }
}
