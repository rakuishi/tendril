import SwiftUI
import TendrilCore

// MARK: 取得

extension AppModel {
    /// ②のブランチの PR。リモートのブランチは、手元に同じ名前が無いときだけ（同じ印を 2 つ出さない）
    func pullRequest(of branch: Branch) -> PullRequest? {
        guard let path = repository?.path, let all = pullRequests[path], !all.isEmpty else { return nil }
        guard branch.isRemote else { return all.find(branch: branch.name, sha: branch.sha) }
        let name = RefSnapshot.localName(ofRemote: branch.name)
        guard branch.name == "origin/" + name, !refs.locals.contains(where: { $0.name == name }) else { return nil }
        return all.find(branch: name, sha: branch.sha)
    }

    /// リモートのブランチから出した、開いている PR
    func openPullRequest(from branch: Branch) -> PullRequest? {
        let name = RefSnapshot.localName(ofRemote: branch.name)
        guard let path = repository?.path, branch.name == "origin/" + name,
              let found = pullRequests[path]?.find(branch: name, sha: branch.sha), found.isOpen else { return nil }
        return found
    }

    /// リポジトリ単位でまとめて取り、全 Worktree で使い回す。失敗しても知らせず、前の内容を残す
    func loadPullRequests(ifOlderThan age: Duration = .zero) {
        guard let path = worktreePath, let repo = repository?.path else { return }
        if let last = pullRequestLoads[repo], .now - last.date < age { return }
        pullRequestLoads[repo]?.task.cancel()
        let github = GitHubPullRequests(client: client, gh: ghPath)
        let task = Task {
            guard let result = await github.load(in: path), !Task.isCancelled else { return }
            if pullRequests[repo] != result { pullRequests[repo] = result }
        }
        pullRequestLoads[repo] = (.now, task)
        // つながらないときに待ち続けない
        Task {
            try? await Task.sleep(for: .seconds(60))
            task.cancel()
        }
    }

    func open(_ pullRequest: PullRequest) { open(web: pullRequest.url) }

    func open(web url: URL) {
        #if DEBUG
        if Snapshot.isRunning { return print("開く \(url)") }
        #endif
        NSWorkspace.shared.open(url)
    }
}

// MARK: 表示

/// CI の結果を記号で、PR の状態を 4 文字で表す。どの状態も幅がそろうよう、等幅の文字にする。クリックするとブラウザで開く
struct PullRequestBadge: View {
    let pullRequest: PullRequest
    @State private var isHovering = false
    @Environment(\.sidebarRowIsSelected) private var isSelected

    var body: some View {
        HStack(spacing: 4) {
            if let checks = pullRequest.checks {
                Image(icon: icon(checks)).font(.system(size: 9, weight: .bold))
                    .foregroundStyle(isSelected ? .white : Color(nsColor: Palette.checks(checks))).frame(width: 10)
            }
            Text(verbatim: state.short).font(.subheadline.monospaced().weight(.medium))
                .foregroundStyle(isSelected ? .white : Color(nsColor: pullRequest.state == .open ? .labelColor : .secondaryLabelColor))
        }
            .padding(.horizontal, 5).frame(height: 17)
            .background(background, in: RoundedRectangle(cornerRadius: 4))
            .fixedSize()
            .contentShape(Rectangle())
            // 行の選択より先に受け取る
            .highPriorityGesture(TapGesture().onEnded { AppModel.shared.open(pullRequest) })
            .onHover { isHovering = $0 }
            .pointerStyle(.link)
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(([title, state.name, checks] + details).compactMap { $0 }.joined(separator: "\n"))
            .accessibilityAddTraits(.isLink)
    }

    /// 選択中の行では、行の色に埋もれないよう CI の結果の色で塗りつぶす
    private var background: AnyShapeStyle {
        guard isSelected else { return isHovering ? AnyShapeStyle(.fill) : AnyShapeStyle(.fill.tertiary) }
        let color = Color(nsColor: pullRequest.checks.map(Palette.checks) ?? .systemGray)
        return AnyShapeStyle(isHovering ? color.mix(with: .black, by: 0.15) : color)
    }

    private func icon(_ checks: PullRequest.Checks) -> Icon {
        switch checks {
        case .passed: .checkmark
        case .failed: .cross
        case .running: .running
        }
    }

    private var state: (short: String, name: String) {
        switch pullRequest.state {
        case .draft: ("DRFT", "Draft")
        case .open: ("OPEN", "Open")
        case .merged: ("MRGD", "Merged")
        case .closed: ("CLSD", "Closed")
        }
    }

    private var title: String { "#\(pullRequest.number) \(pullRequest.title)" }

    /// 状態と CI の結果は印で見えているので、説明には書かない
    private var help: String { ([title] + details).compactMap { $0 }.joined(separator: "\n") }

    private var details: [String?] {
        let review: String? = switch pullRequest.review {
        case .approved: String(localized: "Approved")
        case .changesRequested: String(localized: "Changes requested")
        case .required: String(localized: "Waiting for review")
        case nil: nil
        }
        return [review, pullRequest.hasConflicts ? String(localized: "Conflicts with “\(pullRequest.base)”") : nil]
    }

    private var checks: String? {
        switch pullRequest.checks {
        case .passed: String(localized: "Checks passed")
        case .failed: String(localized: "Checks failed")
        case .running: String(localized: "Checks running")
        case nil: nil
        }
    }
}
