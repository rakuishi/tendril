import SwiftUI
import TendrilCore

/// ブランチを作るとき、または名前を変えるときに、名前を入れるシート
struct NewBranchSheet: View {
    @Environment(AppModel.self) private var model
    let request: NewBranchRequest
    @State private var name: String
    @FocusState private var isFocused: Bool

    init(request: NewBranchRequest) {
        self.request = request
        _name = State(initialValue: request.suggestedName)
    }

    private var problem: BranchNameProblem? {
        BranchNameProblem.find(in: name, existing: model.refs.locals.map(\.name).filter { $0 != request.renamed?.name })
    }

    /// 入力欄の下に出す説明。名前に問題があれば、その理由
    private var note: (text: String, isProblem: Bool)? {
        // 開いた直後の名前は元のブランチと同じなので、書き換えるまでは何も言わない
        if name == request.suggestedName, problem != nil { return nil }
        if !name.isEmpty, let problem {
            let text = switch problem {
            case .invalid: String(localized: "This name can’t be used. Avoid spaces and symbols such as ~ ^ : ? * [")
            case .exists: String(localized: "A branch with this name already exists.")
            case .overlaps(let other): String(localized: "Can’t be used together with the existing branch “\(other)”.")
            }
            return (text, true)
        }
        if request.makesWorktree, !name.isEmpty, let path = model.newWorktreePath(for: name) {
            return ((path as NSString).abbreviatingWithTildeInPath, false)
        }
        if let branch = request.renamed, let upstream = branch.upstream, !branch.isUpstreamGone {
            return (String(localized: "“\(upstream)” on the remote keeps its name."), false)
        }
        return nil
    }

    private var title: String {
        if let branch = request.renamed { return String(localized: "Rename “\(branch.name)”") }
        return request.makesWorktree ? String(localized: "New Branch and Worktree") : String(localized: "New Branch")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                TextField("Branch name", text: $name).textFieldStyle(.roundedBorder).focused($isFocused).autocorrectionDisabled()
                // 出たり消えたりしても、シートの大きさが変わらないようにする
                Text(verbatim: note?.text ?? " ").font(.subheadline).foregroundStyle(note?.isProblem == true ? Color(nsColor: Palette.removed) : .secondary)
                    .lineLimit(1).truncationMode(.middle).help(note?.text ?? "")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.newBranch = nil }.keyboardShortcut(.cancelAction)
                Button(request.renamed == nil ? "Create" : "Rename") { model.submit(request, name: name) }
                    .keyboardShortcut(.defaultAction).disabled(problem != nil || name == request.renamed?.name)
            }
        }
        .padding(20).frame(width: 400)
        .onAppear { isFocused = true }
    }
}
