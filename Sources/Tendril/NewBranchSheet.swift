import SwiftUI
import TendrilCore

/// 新しいブランチの名前を入れるシート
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
        BranchNameProblem.find(in: name, existing: model.refs.locals.map(\.name))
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
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.makesWorktree ? "New Branch and Worktree" : "New Branch").font(.headline)
            VStack(alignment: .leading, spacing: 4) {
                TextField("Branch name", text: $name).textFieldStyle(.roundedBorder).focused($isFocused).autocorrectionDisabled()
                // 出たり消えたりしても、シートの大きさが変わらないようにする
                Text(verbatim: note?.text ?? " ").font(.subheadline).foregroundStyle(note?.isProblem == true ? Color(nsColor: Palette.removed) : .secondary)
                    .lineLimit(1).truncationMode(.middle).help(note?.text ?? "")
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { model.newBranch = nil }.keyboardShortcut(.cancelAction)
                Button("Create") { model.submit(request, name: name) }
                    .keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
        .padding(20).frame(width: 400)
        .onAppear { isFocused = true }
    }
}
