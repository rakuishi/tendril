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
        background(BranchDragSource(branch: branch, model: model))
    }

    /// 落とせるものが上に来たら、枠と、離すと何が起きるかの説明を出す
    func dropTarget(model: AppModel, isEnabled: Bool = true, accepts: @escaping (DragItem) -> Bool = { _ in true },
                    tip: @escaping (DragItem) -> String, perform: @escaping (DragItem) -> Void) -> some View {
        modifier(DropTarget(model: model, isEnabled: isEnabled, accepts: accepts, tip: tip, perform: perform))
    }
}

private struct DropTarget: ViewModifier {
    let model: AppModel
    let isEnabled: Bool
    let accepts: (DragItem) -> Bool
    let tip: (DragItem) -> String
    let perform: (DragItem) -> Void
    @State private var isTargeted = false
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .background(isTargeted ? Color(nsColor: Palette.selection).opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay { if isTargeted { RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: Palette.selection), lineWidth: 2) } }
            .onDrop(of: [.text], delegate: Delegate(target: self, isTargeted: $isTargeted))
    }

    private struct Delegate: DropDelegate {
        let target: DropTarget
        @Binding var isTargeted: Bool

        func validateDrop(info: DropInfo) -> Bool { target.isEnabled && target.model.dragged.map(target.accepts) == true }
        func dropEntered(info: DropInfo) {
            isTargeted = true
            showTip()
        }
        func dropExited(info: DropInfo) {
            isTargeted = false
            DropTip.shared.hide(for: target.id)
        }
        private func showTip() {
            if let item = target.model.dragged { DropTip.shared.show(target.tip(item), for: target.id) }
        }
        func dropUpdated(info: DropInfo) -> DropProposal? {
            showTip()
            return DropProposal(operation: .copy)
        }
        func performDrop(info: DropInfo) -> Bool {
            isTargeted = false
            DropTip.shared.hide()
            guard let item = target.model.dragged else { return false }
            target.model.dragged = nil
            target.perform(item)
            return true
        }
    }
}
