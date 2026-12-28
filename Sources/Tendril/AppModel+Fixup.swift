import Foundation
import TendrilCore

/// ステージした変更を、どこに入れるか
enum CommitDestination: Hashable {
    case new, amend
    /// 混ぜる先の SHA
    case fixup(String)
}

// MARK: Fixup

extension AppModel {
    var commitDestination: CommitDestination {
        if let commit = fixupTarget { return .fixup(commit.sha) }
        return isAmending ? .amend : .new
    }

    /// 選んだあとにブランチが変わり、混ぜられなくなったものは無視する
    var fixupTarget: Commit? {
        guard let sha = worktreePath.flatMap({ fixupTargets[$0] }) else { return nil }
        return commitTargets.fixups.first { $0.sha == sha }
    }

    func setDestination(_ destination: CommitDestination) {
        guard let path = operablePath, destination != commitDestination else { return }
        fixupTargets[path] = nil
        setAmending(destination == .amend)
        if case .fixup(let sha) = destination { fixupTargets[path] = sha }
    }

    func canFixup(_ commit: Commit) -> Bool { status.operation == nil && commitTargets.fixups.contains { $0.sha == commit.sha } }

    /// 履歴から選んだとき。ステージする画面に移る
    func startFixup(_ commit: Commit) {
        setDestination(.fixup(commit.sha))
        select(sidebar: .changes)
    }

    func commitFixup(_ target: Commit) {
        guard operablePath != nil else { return }
        isCommitting = true
        PaneController.current?.leaveDiff()
        enqueue(String(localized: "Couldn’t commit"), note: String(localized: "Your changes are still here.")) { [self] client, path in
            defer { isCommitting = false }
            record(try await client.commitFixup(of: target, in: path), at: path)
            fixupTargets[path] = nil
        }
    }

    // MARK: 統合

    /// プッシュの前に、積んである Fixup を統合するか聞く
    func offerIntegration(_ plan: FixupPlan, target: PushTarget, force: Bool, at path: String) {
        let force = force || plan.rewritesPushed, isAsked = force && !plan.rewritesPushed
        var message = [plan.count == 1 ? String(localized: "Combines 1 fixup with the commit it’s for.") : String(localized: "Combines \(plan.count) fixups with the commits they’re for.")]
        if force { message.append(String(localized: "“\(target.name)” will be replaced with the result.")) }
        if let upstream = target.replacedUpstream {
            message.append(String(localized: "This branch tracks “\(upstream)”, which has a different name. After pushing, it will track “\(target.name)” instead. “\(upstream)” won’t change."))
        }
        let undo = "\n\n" + String(localized: "You can undo this with ⌘Z until you quit the app.")
        var item = Confirmation(
            title: force ? String(localized: "Integrate fixups and force push?") : String(localized: "Integrate fixups before pushing?"),
            message: message.joined(separator: "\n") + (force ? undo : ""),
            button: force ? String(localized: "Integrate and Force Push") : String(localized: "Integrate and Push"), isDestructive: false
        ) { [self] in if worktreePath == path { push(to: target, force: force, integrating: plan) } }
        if !plan.isUpToDate {
            item.alternative = (isAsked ? String(localized: "Force Push As Is") : String(localized: "Push As Is"), { [self] in
                if worktreePath == path { push(to: target, force: isAsked) }
            })
            item.isAlternativeDestructive = isAsked
        }
        confirmation = item
    }

    /// 統合できたら true。競合などで止まったら、プッシュはしない
    func integrate(_ plan: FixupPlan, _ client: GitClient, at path: String) async throws -> Bool {
        // 途中で止めると中途半端な状態が残るので、中止を受け付けない
        let result = try await Task { try await client.integrateFixups(plan, in: path) }.value
        switch result {
        case .upToDate: return true
        case .finished(let entry):
            record(entry, at: path)
            endAmending(at: path)
            return true
        case .changesConflicted(let entry):
            record(entry, at: path)
            endAmending(at: path)
            reportConflictedChanges(String(localized: "The fixups are integrated, but not pushed yet. Fix the conflicted files, then push.\nYour original changes are also in the stash “autostash”."), at: path)
            return false
        case .stopped:
            endAmending(at: path)
            reportStopped(.fixup, at: path)
            return false
        }
    }
}
