import SwiftUI
import TendrilCore

extension AppModel {
    /// ログインしたあとアプリに戻ってきたら、すぐに出す。ログイン中なら、続けて問い合わせない
    func loadAccount() {
        if let last = accountLoad, .now - last < .seconds(account == nil ? 3 : 600) { return }
        accountLoad = .now
        let gh = ghPath
        Task {
            // 通信に失敗したときは、前の内容を残す
            let result: GitHubAccount?
            do { result = try await GitHubAccount.load(gh: gh) } catch { return }
            guard gh == ghPath else { return }
            // 未ログインのままでは、PR も非公開リポジトリのアバターも取れていないので、ログインしたら取り直す
            if isSignedOut, result != nil {
                loadPullRequests()
                loadAvatars(retriesNow: true)
            }
            account = result
            isSignedOut = result == nil
        }
    }
}

/// ①の一番下に出す、gh でログインしているアカウント。まだわからない間は出さない
struct AccountFooter: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let account = model.account {
            footer(account.name, help: String(localized: "Signed in to GitHub as \(account.login)"), isSignedIn: true) { avatar(account) }
        } else if model.isSignedOut {
            footer(String(localized: "Not signed in to GitHub"), help: signInHelp, isSignedIn: false) { placeholder }
        }
    }

    private var signInHelp: String {
        FileManager.default.isExecutableFile(atPath: model.ghPath)
            ? String(localized: "To show pull requests, run “gh auth login” in Terminal.")
            : String(localized: "gh was not found. Install it, or set its path in Settings.")
    }

    private func footer(_ title: String, help: String, isSignedIn: Bool, @ViewBuilder icon: () -> some View) -> some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 7) {
                icon().frame(width: 20, height: 20)
                Text(verbatim: title).font(.body).foregroundStyle(isSignedIn ? .primary : .secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).frame(height: 36)
        }
        .paneBackground(0)
        .contentShape(Rectangle())
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isSignedIn ? help : title + "\n" + help)
    }

    private var placeholder: some View {
        // アイコンの余白の分だけ広げて、アバターと同じ大きさの丸にする
        Image(icon: .person).resizable().scaleEffect(1.2).foregroundStyle(.secondary)
    }

    @ViewBuilder private func avatar(_ account: GitHubAccount) -> some View {
        let store = AvatarStore.shared
        // version を読んで、画像が届いたら描き直す
        if store.version >= 0, let url = account.avatar, let image = store.image(at: url) {
            Image(nsImage: image).resizable().clipShape(Circle())
                .overlay { Circle().strokeBorder(.primary.opacity(0.2)) }
        } else {
            placeholder
        }
    }
}
