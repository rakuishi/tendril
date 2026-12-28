import SwiftUI
import TendrilCore

/// 作業場所をほかのアプリで開く。名前だけでは見分けにくいので、アプリのアイコンを添える
struct OpenMenu: View {
    let path: String
    let webURL: URL?
    let model: AppModel

    var body: some View {
        Menu("Open in") {
            item(Text(verbatim: "Finder"), URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), icon: .folder) { model.revealInFinder(path) }
            item(Text(verbatim: AppModel.terminal.appName), AppModel.terminal, icon: .terminal) { model.openInTerminal(path) }
            if let webURL {
                let browser = NSWorkspace.shared.urlForApplication(toOpen: webURL)
                item(browser.map { Text(verbatim: $0.appName) } ?? Text("Browser"), browser, icon: .globe) { model.open(web: webURL) }
            }
        }
    }

    private func item(_ title: Text, _ app: URL?, icon: Icon, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { title } icon: {
                if let app { Image(nsImage: Self.icon(of: app)) } else { Image(icon: icon) }
            }
            .labelStyle(.titleAndIcon)
        }
    }

    private static func icon(of app: URL) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: app.path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}
