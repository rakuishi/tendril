import SwiftUI

/// ドラッグ中、離すと何が起きるかをカーソルのそばに出す小さな説明。
/// ペインの端で切れず、つかんでいるものの絵にも隠れないよう、別のウインドウで出す
@MainActor
final class DropTip {
    static let shared = DropTip()
    private(set) var text: String?
    private var owner: AnyHashable?
    private let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    /// 確認用に、出している中身を見せる
    var view: NSView? { text == nil ? nil : panel.contentView }

    private init() {
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = NSWindow.Level(Int(CGWindowLevelForKey(.draggingWindow)) + 1)
    }

    /// カーソルの右上に出し、動きに合わせる。画面からはみ出すときは内側に寄せる
    func show(_ text: String, for owner: AnyHashable) {
        self.owner = owner
        if self.text != text {
            self.text = text
            let content = NSHostingView(rootView: Label(text: text))
            panel.contentView = content
            panel.setContentSize(content.fittingSize)
        }
        let mouse = NSEvent.mouseLocation, size = panel.frame.size
        var origin = NSPoint(x: mouse.x + 14, y: mouse.y + 14)
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })?.visibleFrame {
            origin.x = max(screen.minX, min(origin.x, screen.maxX - size.width))
            if origin.y + size.height > screen.maxY { origin.y = mouse.y - size.height - 24 }
        }
        panel.setFrameOrigin(origin)
        if !panel.isVisible { panel.orderFrontRegardless() }
    }

    /// 隣の行へ移ったとき、先に出た新しい説明を、前の行が消さないようにする
    func hide(for owner: AnyHashable) {
        if self.owner == owner { hide() }
    }
    func hide() {
        (text, owner) = (nil, nil)
        panel.orderOut(nil)
    }

    private struct Label: View {
        let text: String
        var body: some View {
            Text(verbatim: text).font(.callout.weight(.medium)).fixedSize()
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        }
    }
}
