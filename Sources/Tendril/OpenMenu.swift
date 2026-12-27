import SwiftUI
import TendrilCore

/// 作業場所をほかのアプリで開く。名前だけでは見分けにくいので、アプリのアイコンを添える
struct OpenMenu: View {
    let path: String
    let webURL: URL?
    let model: AppModel

    var body: some View {
        Menu("Open in") {
            item(Text(verbatim: "Finder"), URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), symbol: "folder") { model.revealInFinder(path) }
            item(Text("Terminal"), Self.application(named: model.terminalApp), symbol: "terminal") { model.open(path, with: model.terminalApp) }
            if let webURL {
                let browser = NSWorkspace.shared.urlForApplication(toOpen: webURL)
                item(browser.map { Text(verbatim: Self.name(of: $0)) } ?? Text("Browser"), browser, symbol: "globe") { model.open(web: webURL) }
            }
        }
    }

    private func item(_ title: Text, _ app: URL?, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { title } icon: {
                if let app { Image(nsImage: Self.icon(of: app)) } else { Image(systemName: symbol) }
            }
            .labelStyle(.titleAndIcon)
        }
    }

    /// 「Google Chrome」など、Finder に出る名前。拡張子を表示する設定でも .app は付けない
    private static func name(of app: URL) -> String {
        let name = FileManager.default.displayName(atPath: app.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private static func icon(of app: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }

    /// 設定に書かれた名前（open -a に渡すもの）から、アプリの場所を探す。見つからなければ nil
    private static func application(named name: String) -> URL? {
        if name.hasPrefix("/") { return FileManager.default.fileExists(atPath: name) ? URL(fileURLWithPath: name) : nil }
        let file = name.hasSuffix(".app") ? name : name + ".app"
        return [NSHomeDirectory() + "/Applications", "/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"]
            .map { URL(fileURLWithPath: $0 + "/" + file) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }
}
