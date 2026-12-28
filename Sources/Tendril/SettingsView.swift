import SwiftUI
import TendrilCore

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                LabeledContent("Root Folder") {
                    Text(verbatim: (model.root as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle).help(model.root)
                    Button("Choose…") { if let path = chooseFolder() { model.root = path; model.rescan() } }
                }
            } footer: {
                Text("Lists the repositories directly inside this folder.")
            }
            Section {
                LabeledContent("Account") { AccountStatus(state: model.accountState) }
                TextField("gh command", text: $model.ghPath)
                    .onChange(of: model.ghPath) {
                        model.accountLoad = nil
                        model.loadAccount()
                    }
            } header: {
                Text(verbatim: "GitHub")
            } footer: {
                if let hint = accountHint { Text(hint) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 300)
        .navigationTitle("Settings")
        .onAppear { model.loadAccount() }
    }

    /// ログインしていないときの、次にすること
    private var accountHint: LocalizedStringKey? {
        guard model.accountState == .signedOut else { return nil }
        return FileManager.default.isExecutableFile(atPath: model.ghPath)
            ? "To show pull requests, run “gh auth login” in Terminal."
            : "gh was not found. Install it, or check the path above."
    }

    private func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

// MARK: GitHub のアカウント

/// gh のログイン状態
enum AccountState: Equatable {
    case checking, signedOut, failed
    case signedIn(GitHubAccount)
}

extension AppModel {
    /// ログインしたあとアプリに戻ってきたら、すぐに出す。ログイン中なら、続けて問い合わせない
    func loadAccount() {
        var isSignedIn = false
        if case .signedIn = accountState { isSignedIn = true }
        if let last = accountLoad, .now - last < .seconds(isSignedIn ? 600 : 3) { return }
        accountLoad = .now
        let gh = ghPath
        Task {
            let result: AccountState
            do { result = try await GitHubAccount.load(gh: gh).map { .signedIn($0) } ?? .signedOut } catch { result = .failed }
            guard gh == ghPath else { return }
            // 通信に失敗したときは、前の内容を残す
            if result == .failed, accountState != .checking { return }
            // 未ログインのままでは、PR も非公開リポジトリのアバターも取れていないので、ログインしたら取り直す
            if accountState == .signedOut, result != .signedOut {
                loadPullRequests()
                loadAvatars(retriesNow: true)
            }
            accountState = result
        }
    }
}

private struct AccountStatus: View {
    let state: AccountState

    var body: some View {
        switch state {
        case .checking: ProgressView().controlSize(.small)
        case .signedOut: Text("Not signed in")
        case .failed: Text("Couldn’t check")
        case .signedIn(let account):
            HStack(spacing: 7) {
                avatar(account).frame(width: 20, height: 20)
                Text(verbatim: account.name).foregroundStyle(.primary)
                if account.name != account.login { Text(verbatim: account.login) }
            }
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Signed in to GitHub as \(account.login)")
        }
    }

    @ViewBuilder private func avatar(_ account: GitHubAccount) -> some View {
        let store = AvatarStore.shared
        // version を読んで、画像が届いたら描き直す
        if store.version >= 0, let url = account.avatar, let image = store.image(at: url) {
            Image(nsImage: image).resizable().clipShape(Circle())
                .overlay { Circle().strokeBorder(.primary.opacity(0.2)) }
        } else {
            // アイコンの余白の分だけ広げて、アバターと同じ大きさの丸にする
            Image(icon: .person).resizable().scaleEffect(1.2)
        }
    }
}
