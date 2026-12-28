import SwiftUI
import TendrilCore

/// ブランチの行のドラッグ。SwiftUI の onDrag は、一度ドラッグすると行が押されたままになり、
/// 次のドラッグを始められないことがある。行の後ろに見えない部品を置き、③の表と同じ AppKit のドラッグにする
struct BranchDragSource: NSViewRepresentable {
    let branch: Branch
    let model: AppModel

    func makeNSView(context: Context) -> BranchDragView { BranchDragView() }
    func updateNSView(_ view: BranchDragView, context: Context) { (view.branch, view.model) = (branch, model) }
}

final class BranchDragView: NSView, NSDraggingSource {
    var branch: Branch?
    var model: AppModel?

    private static let views = NSHashTable<BranchDragView>.weakObjects()
    /// ボタンを押した行と、その位置
    private static var pressed: (view: BranchDragView, location: NSPoint)?
    /// クリックは SwiftUI の行が受けるので、ドラッグになったときだけ横取りする
    private static let monitor: Any? = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
        nonisolated(unsafe) let event = event
        return MainActor.assumeIsolated { handle(event) } ? nil : event
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        _ = Self.monitor
        if window == nil { Self.views.remove(self) } else { Self.views.add(self) }
    }

    private static func handle(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            let location = event.locationInWindow
            pressed = views.allObjects.first { view in
                // visibleRect は、自分の範囲より広いことがある
                view.window === event.window && !view.isHiddenOrHasHiddenAncestor
                    && view.bounds.intersection(view.visibleRect).contains(view.convert(location, from: nil))
            }.map { ($0, location) }
        case .leftMouseDragged:
            guard let (view, start) = pressed else { return false }
            // 手ぶれでは始めない
            guard hypot(event.locationInWindow.x - start.x, event.locationInWindow.y - start.y) > 4 else { return false }
            pressed = nil
            view.beginDrag(with: event)
            return true
        default: pressed = nil
        }
        return false
    }

    private func beginDrag(with event: NSEvent) {
        guard let branch, let model, let window else { return }
        // ドラッグを始めると、離した合図は行に届かない。押されたままにならないよう、行の外で離したことにする
        if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: -10_000, y: -10_000), modifierFlags: [], timestamp: event.timestamp,
                                       windowNumber: window.windowNumber, context: nil, eventNumber: event.eventNumber, clickCount: 0, pressure: 0) { window.sendEvent(up) }
        model.dragged = .branch(branch)
        let item = NSDraggingItem(pasteboardWriter: branch.name as NSString)
        let preview = NSHostingView(rootView: BranchDragPreview(branch: branch))
        let point = convert(event.locationInWindow, from: nil), size = preview.fittingSize
        preview.frame.size = size
        var image: NSImage?
        if let rep = preview.bitmapImageRepForCachingDisplay(in: preview.bounds) {
            preview.cacheDisplay(in: preview.bounds, to: rep)
            image = NSImage(size: size)
            image?.addRepresentation(rep)
        }
        item.setDraggingFrame(NSRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        model?.dragged = nil
        DropTip.shared.hide()
    }
}

private struct BranchDragPreview: View {
    let branch: Branch
    var body: some View {
        Label { Text(verbatim: branch.name) } icon: { Image(icon: branch.isRemote ? "cloud" : "git.branch") }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            .fixedSize()
    }
}
