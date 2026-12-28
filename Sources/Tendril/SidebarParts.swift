import Observation
import SwiftUI
import TendrilCore

/// 削除など、取り戻しにくい操作のメニュー項目。macOS は role を付けても赤くしないので、色を付ける
struct DestructiveMenuButton: View {
    let title: LocalizedStringKey
    let isDisabled: Bool
    let action: () -> Void

    init(_ title: LocalizedStringKey, isDisabled: Bool = false, action: @escaping () -> Void) {
        (self.title, self.isDisabled, self.action) = (title, isDisabled, action)
    }

    var body: some View {
        Button(role: .destructive, action: action) {
            // 押せないときは、ほかの項目と同じ灰色にする
            isDisabled ? Text(title) : Text(title).foregroundStyle(Color(nsColor: Palette.removed))
        }
        .disabled(isDisabled)
    }
}

/// ①②と、③の Changes で共通の寸法。システム設定の「サイドバーのアイコンサイズ」（小・中・大）に合わせる。
struct SidebarMetrics {
    let rowHeight: CGFloat
    /// 2 行の行の高さ
    var tallRowHeight: CGFloat { rowHeight + 16 }
    let headerHeight: CGFloat
    let iconWidth: CGFloat
    let text: Font
    let detail: Font
    /// text と同じ大きさ。AppKit の部品で使う
    let textStyle: NSFont.TextStyle

    init(_ size: SidebarRowSize) {
        switch size {
        case .small: (rowHeight, headerHeight, iconWidth, text, detail, textStyle) = (24, 20, 16, .subheadline, .subheadline, .subheadline)
        case .large: (rowHeight, headerHeight, iconWidth, text, detail, textStyle) = (32, 26, 21, .title3, .body, .title3)
        default: (rowHeight, headerHeight, iconWidth, text, detail, textStyle) = (28, 22, 18, .body, .subheadline, .body)
        }
    }
}

/// ①②のキーボード操作の状態
@MainActor @Observable
final class PaneFocus {
    static let shared = PaneFocus()
    /// ①②のうち、今キー入力を受けているペイン
    fileprivate(set) var focused: Int?
    /// ペインごとの、キーボードで今いる見出し・フォルダ
    var cursors: [Int: String] = [:]
}

/// キー入力を受け取る、見えない部品。
/// SwiftUI の onKeyPress には長押しの 2 回目以降が届かないので、AppKit で受ける。
final class KeyCatcherView: NSView {
    var pane = 0
    var onKey: (NSEvent) -> Bool = { _ in false }

    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool {
        PaneFocus.shared.focused = pane
        return true
    }
    override func resignFirstResponder() -> Bool {
        if PaneFocus.shared.focused == pane { PaneFocus.shared.focused = nil }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if !onKey(event) { super.keyDown(with: event) }
    }
}

private struct KeyCatcher: NSViewRepresentable {
    let pane: Int
    let onKey: (NSEvent) -> Bool
    func makeNSView(context: Context) -> KeyCatcherView { KeyCatcherView() }
    func updateNSView(_ view: KeyCatcherView, context: Context) {
        view.pane = pane
        view.onKey = onKey
    }
}

/// 矢印キーで動かせる一覧
struct SidebarScroll<ID: Hashable, Content: View>: View {
    let pane: Int
    /// 長押し中は描き直しより先に次のキーが来るので、そのつど最新の値を読む
    let nodes: () -> [OutlineNavigator<ID>.Node]
    let selection: () -> ID?
    /// 折りたたんでいる見出しとフォルダ
    @Binding var collapsed: Set<String>
    let onSelect: (ID) -> Void
    /// 変わったら、一番上から見せる
    var source: String?
    var onReturn: (ID) -> Void = { _ in }
    @ViewBuilder let content: Content
    @Environment(\.controlActiveState) private var windowState

    /// 見出しやフォルダの上にいるときだけ値を持つ。それ以外は選択中の行にいる
    private var cursor: String? {
        get { PaneFocus.shared.cursors[pane] }
        nonmutating set { PaneFocus.shared.cursors[pane] = newValue }
    }

    var body: some View {
        let isFocused = PaneFocus.shared.focused == pane && windowState != .inactive
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) { content }
                    .padding(.horizontal, 8).padding(.vertical, 8)
                    .id("top")
            }
            .hidesTopEdgeEffect()
            .background(KeyCatcher(pane: pane) { handle($0, proxy) })
            .onChange(of: selection()) { cursor = nil }
            .onChange(of: source) {
                cursor = nil
                proxy.scrollTo("top", anchor: .top)
            }
        }
        .environment(\.sidebarFocused, isFocused)
        .environment(\.sidebarCursor, isFocused ? cursor : nil)
        .paneBackground(pane)
        .simultaneousGesture(TapGesture().onEnded {
            PaneController.current?.focusPane(pane)
            cursor = nil
        })
    }

    private func handle(_ event: NSEvent, _ proxy: ScrollViewProxy) -> Bool {
        // ⌘ や ⇧ との組み合わせは、メニューなどに任せる
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .shift]) else { return false }
        let selection = selection()
        let key: OutlineNavigator<ID>.Key
        switch event.specialKey {
        case .upArrow: key = .up
        case .downArrow: key = .down
        case .leftArrow: key = event.modifierFlags.contains(.option) ? .collapse : .left
        case .rightArrow: key = .right
        case .carriageReturn, .enter:
            if let cursor { collapsed.formSymmetricDifference([cursor]) } else if let selection { onReturn(selection) }
            return true
        default: return false
        }
        let position = cursor.map { .group($0) } ?? selection.map { OutlineNavigator<ID>.Position.item($0) }
        let action = OutlineNavigator(nodes: nodes(), hasPreviousPane: pane > 0).action(for: key, at: position)
        // 長押しでは、ペインの移動や開閉まで一気に進まないようにする
        if event.isARepeat, key == .left || key == .right || key == .collapse { return true }
        switch action {
        case .move(.item(let id)):
            cursor = nil
            onSelect(id)
            proxy.scrollTo(id)
        case .move(.group(let key)):
            cursor = key
            proxy.scrollTo("group:" + key)
        case .open(let key): collapsed.remove(key)
        case .close(let key):
            collapsed.insert(key)
            cursor = key
        case .previousPane: PaneController.current?.focusPane(pane - 1)
        case .nextPane: PaneController.current?.focusPane(pane + 1)
        case .none: break
        }
        return true
    }
}

extension View {
    /// ②の背景。選ぶ場所だとわかる程度に、ごく薄くする。①は標準のサイドバーの素材に任せる
    @ViewBuilder func paneBackground(_ pane: Int) -> some View {
        if pane == 0 { self } else { modifier(PaneBackground()) }
    }
}

private struct PaneBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background(Color.primary.opacity(colorScheme == .dark ? 0.03 : 0.02))
            .background(Color(nsColor: .windowBackgroundColor))
    }
}

private extension View {
    /// macOS 26 以降は、スクロールする中身がバーの下に入るときのために、上端に帯を重ねる。
    /// フルスクリーンでは、バーの下に入らないこの一覧にも重なって先頭の行が隠れるので、出さない
    @ViewBuilder func hidesTopEdgeEffect() -> some View {
        if #available(macOS 26, *) { scrollEdgeEffectHidden(true, for: .top) } else { self }
    }
}

/// 選択の見た目。③のファイル一覧（macOS 標準の一覧）と同じ色にする
private enum SelectionStyle {
    case none, inactive, active

    var background: Color {
        switch self {
        case .none: .clear
        case .inactive: Color(nsColor: .unemphasizedSelectedContentBackgroundColor)
        case .active: Color(nsColor: Palette.selection)
        }
    }
    func text(_ normal: Color) -> Color {
        self == .active ? Color(nsColor: .alternateSelectedControlTextColor) : normal
    }
}

extension EnvironmentValues {
    @Entry var sidebarFocused = false
    /// 行が強調色で選択されているか。右端の印の色を、背景に埋もれないように変える
    @Entry var sidebarRowIsActive = false
    /// 行が選択されているか。強調色か灰色かは問わない
    @Entry var sidebarRowIsSelected = false
    /// キーボードで今いる見出し・フォルダ
    @Entry var sidebarCursor: String?
}

struct SidebarRow<Trailing: View>: View {
    let icon: Icon
    /// アイコンの色。強調色で選択されている間は、ほかと同じ白にする
    var iconColor = Color.secondary
    let title: String
    /// 名前の下に、少し小さく添えるもの。あれば 2 行になる
    var detail: String?
    /// フォルダの中のブランチなど、出している名前が一部だけのときの全体。名前が省かれたら、説明に出す
    var fullTitle: String?
    /// マウスを重ねたときの説明。画面でわかることは書かない
    var help: [String] = []
    /// 今いるブランチ。アイコンと名前を、③のラベルと同じ青で塗る
    var isCurrent = false
    var isSelected = false
    var isDisabled = false
    var indent = 0
    /// フォルダの行のときの、開閉のキー
    var groupKey: String?
    let action: () -> Void
    @ViewBuilder var trailing: Trailing
    @State private var isHovering = false
    @State private var isTitleCut = false
    @State private var isDetailCut = false
    @Environment(\.sidebarFocused) private var isFocused
    @Environment(\.sidebarCursor) private var cursor
    @Environment(\.sidebarRowSize) private var rowSize
    private var metrics: SidebarMetrics { SidebarMetrics(rowSize) }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                HStack(spacing: 7) {
                    Image(icon: icon).font(metrics.text.weight(.medium)).foregroundStyle(currentText ?? style.text(iconColor))
                        .frame(width: metrics.iconWidth)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: title).font(metrics.text).foregroundStyle(currentText ?? style.text(.primary)).reportsCut($isTitleCut)
                        if let detail { Text(verbatim: detail).font(metrics.detail).foregroundStyle(style.text(.secondary)).reportsCut($isDetailCut) }
                    }
                    .truncationMode(.middle)
                }
                .background {
                    if isCurrent {
                        // 外へはみ出して塗り、アイコンと文字の位置をほかの行とそろえる
                        RoundedRectangle(cornerRadius: 5).fill(style == .active ? .white : Color(nsColor: Palette.label(.head)))
                            .frame(height: metrics.rowHeight - 8)
                            .padding(.leading, -4).padding(.trailing, -6)
                    }
                }
                Spacer(minLength: 4)
                trailing.font(metrics.detail.monospacedDigit()).foregroundStyle(style.text(.secondary))
                    .environment(\.sidebarRowIsActive, style == .active).environment(\.sidebarRowIsSelected, style != .none)
            }
            .padding(.leading, 8 + CGFloat(indent) * metrics.iconWidth).padding(.trailing, 8)
            .frame(height: detail == nil ? metrics.rowHeight : metrics.tallRowHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .onHover { isHovering = $0 }
        .help(((isTitleCut ? [fullTitle ?? title] : []) + (isDetailCut ? [detail ?? ""] : []) + help).joined(separator: "\n"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// 塗りの上に載せる、アイコンと名前の色
    private var currentText: Color? {
        isCurrent ? Color(nsColor: style == .active ? Palette.selection : Palette.headText) : nil
    }

    private var style: SelectionStyle {
        if groupKey != nil, groupKey == cursor { return .active }
        if isSelected { return isFocused && cursor == nil ? .active : .inactive }
        return .none
    }

    private var background: Color {
        style == .none && isHovering && !isDisabled ? .primary.opacity(0.05) : style.background
    }
}

/// 未コミットの変更がある印。テーマカラー（アクセントカラー）で示す
struct DirtyDot: View {
    @Environment(\.sidebarRowIsActive) private var isActive
    var body: some View {
        Circle().fill(isActive ? Color(nsColor: .alternateSelectedControlTextColor) : .accentColor)
            .frame(width: 7, height: 7).accessibilityLabel("Has uncommitted changes")
    }
}

/// クリックで折りたためる見出し。矢印は、折りたたみ中かマウスを重ねたときだけ出す。
struct SidebarHeader<Trailing: View>: View {
    let key: String
    let title: String
    var count: Int?
    @Binding var isExpanded: Bool
    @ViewBuilder var trailing: Trailing
    @State private var isHovering = false
    @Environment(\.sidebarCursor) private var cursor
    @Environment(\.sidebarRowSize) private var rowSize
    private var metrics: SidebarMetrics { SidebarMetrics(rowSize) }

    private var style: SelectionStyle { cursor == key ? .active : .none }

    var body: some View {
        Button { isExpanded.toggle() } label: {
            HStack(spacing: 5) {
                Text(title).font(metrics.detail.weight(.medium)).lineLimit(1).truncationMode(.middle)
                if let count, !isExpanded { Text(verbatim: "\(count)").font(metrics.detail.monospacedDigit()).foregroundStyle(.tertiary) }
                Image(icon: .chevronRight).font(metrics.detail.weight(.semibold)).imageScale(.small)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .opacity(isHovering || !isExpanded || cursor == key ? 1 : 0)
                Spacer(minLength: 4)
                trailing
            }
            .foregroundStyle(style.text(.secondary))
            .padding(.horizontal, 8)
            .frame(height: metrics.headerHeight)
            .background(style.background, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { isHovering = $0 }
        .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
        .id("group:" + key)
    }
}

struct AheadBehind: View {
    let ahead: Int, behind: Int
    var body: some View {
        if ahead > 0 || behind > 0 {
            HStack(spacing: 5) {
                if ahead > 0 { count(ahead, .push, label: "↑\(ahead)") }
                if behind > 0 { count(behind, .pull, label: "↓\(behind)") }
            }
            .fixedSize()
        }
    }

    /// Push / Pull ボタンや③と同じ矢印
    private func count(_ value: Int, _ icon: Icon, label: String) -> some View {
        HStack(spacing: 2) {
            Image(icon: icon).fontWeight(.medium)
            Text(verbatim: "\(value)")
        }
        .accessibilityElement(children: .ignore).accessibilityLabel(Text(verbatim: label))
    }
}

struct EmptyLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 折りたたみ状態（折りたたんだものの集合）を、展開中かどうかの Binding に変える
func expansion(_ set: Binding<Set<String>>, _ key: String) -> Binding<Bool> {
    Binding(get: { !set.wrappedValue.contains(key) },
            set: { if $0 { set.wrappedValue.remove(key) } else { set.wrappedValue.insert(key) } })
}
