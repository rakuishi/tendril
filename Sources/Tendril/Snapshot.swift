#if DEBUG
import AppKit

/// 開発時の動作確認用。TENDRIL_SNAPSHOT_DIR を指定して起動すると、主な画面を PNG に書き出して終了する。
/// TENDRIL_SNAPSHOT_WORKTREE で対象の作業場所（パス）を選べる。
@MainActor
enum Snapshot {
    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["TENDRIL_SNAPSHOT_DIR"] else { return }
        let model = AppModel.shared
        Task {
            func wait() async { try? await Task.sleep(for: .seconds(1.5)) }
            await wait(); await wait()
            if let path = env["TENDRIL_SNAPSHOT_WORKTREE"] { model.select(worktree: path); await wait() }
            if let partial = model.files.first(where: { $0.changes.count == 2 }) ?? model.files.first(where: { $0.change.kind == .modified }) {
                model.select(file: partial.path); await wait()
            }
            save(dir + "/1-working-copy.png")
            // ステージを変えるので、確認用のリポジトリでだけ指定する
            if env["TENDRIL_SNAPSHOT_STAGE"] == "1" {
                model.setStaged(true, model.files); model.setStaged(false, model.files.filter { $0.change.kind == .untracked })
                await wait()
                save(dir + "/1b-staged.png")
                model.toggleSelectedFiles(); await wait()
                save(dir + "/1c-toggled.png")
            }
            // "down right ..." を実際のキー入力として送り、1 回ごとに状態を出す
            if let keys = env["TENDRIL_SNAPSHOT_KEYS"] {
                PaneController.current?.focusPane(0); await wait()
                print("開始", state())
                for key in keys.split(separator: " ").map(String.init) {
                    if key.hasPrefix("hold-") {
                        // 長押し：30 ミリ秒ごとに 20 回。画面が止まった最長時間を測る
                        let clock = ContinuousClock(), start = clock.now
                        var worst = Duration.zero, seen: Set<String> = []
                        for i in 0..<20 {
                            let before = clock.now
                            send(String(key.dropFirst(5)), isRepeat: i > 0, releases: i == 19)
                            try? await Task.sleep(for: .milliseconds(30))
                            worst = max(worst, clock.now - before)
                            seen.insert("\(model.worktreePath ?? "")|\(model.sidebarItem)|\(PaneFocus.shared.cursors)|\(model.filePath ?? "")")
                        }
                        let scroll = PaneController.current?.table(inPane: 3)?.enclosingScrollView?.contentView.bounds.minY ?? 0
                        print("長押し 20 回：④の位置 \(scroll) \(clock.now - start)（理想 0.6 秒） 最長 \(worst) 通った行 \(seen.count)")
                    } else if !act(key) { send(key) }
                    try? await Task.sleep(for: .milliseconds(500))
                    print(key.padding(toLength: 8, withPad: " ", startingAt: 0), state())
                    if key.hasPrefix("shot") { save(dir + "/" + (key == "shot" ? "keys" : String(key.dropFirst(5))) + ".png") }
                }
                exit(0)
            }
            if let ref = model.refs.locals.first(where: \.isHead)?.refName {
                model.select(sidebar: .ref(ref)); await wait(); await wait()
                save(dir + "/2-branch.png")
                if let table = PaneController.current?.table(inPane: 3) {
                    table.scroll(NSPoint(x: 0, y: 900)); await wait()
                    save(dir + "/3-scrolled.png")
                }
            }
            model.collapsedSections.remove("stashes")
            if let stash = model.stashes.first {
                model.select(sidebar: .stash(stash.sha)); await wait()
                save(dir + "/4-stash.png")
            }
            print("repositories=\(model.repositories.count) commits=\(model.commits.count) error=\(model.errorMessage ?? "なし")")
            exit(0)
        }
    }

    /// キー以外の操作。type=文字、press=④のボタン名、lines=④で選ぶ行（3-4）、amend、commit、discard、ok（確認に答える）
    private static func act(_ name: String) -> Bool {
        let model = AppModel.shared
        let parts = name.split(separator: "=", maxSplits: 1).map(String.init)
        guard let window = NSApp.windows.first(where: { $0.frame.width > 800 }) else { return false }
        func find<T: NSView>(_ type: T.Type, in view: NSView?, _ matches: @escaping (T) -> Bool) -> T? {
            guard let view else { return nil }
            if let found = view as? T, matches(found) { return found }
            return view.subviews.lazy.compactMap { find(type, in: $0, matches) }.first
        }
        switch parts[0] {
        case "type":
            // 入力欄にいなければ、件名から始める
            if !(window.firstResponder is MessageTextView) { PaneController.current?.focusMessage(.subject) }
            guard let editor = window.firstResponder as? NSTextView else { return false }
            editor.insertText(parts[1].replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "\\n", with: "\n"), replacementRange: editor.selectedRange())
        case "command": // 入力欄に改行などの操作を送る（キーと同じ経路）
            guard let editor = window.firstResponder as? NSTextView else { return true }
            editor.doCommand(by: Selector(parts[1] + ":"))
        case "press":
            guard let button = find(NSButton.self, in: PaneController.current?.table(inPane: 3), { $0.title == parts[1].replacingOccurrences(of: "_", with: " ") }) else {
                print("ボタンがありません：\(parts[1])"); return true
            }
            button.performClick(nil)
        case "lines":
            let range = parts[1].split(separator: "-").compactMap { Int($0) }
            PaneController.current?.table(inPane: 3)?.selectRowIndexes(IndexSet(range[0]...range[1]), byExtendingSelection: false)
        case "scroll": // ④を下へ送る
            let table = PaneController.current?.table(inPane: 3)
            table?.scroll(NSPoint(x: 0, y: Double(parts[1]) ?? 0))
        case "amend": model.setAmending(!model.isAmending)
        case "commit": model.commitStaged()
        case "discard": model.confirmDiscard(model.selectedFiles)
        case "stash": model.stashChanges(message: parts.count > 1 ? parts[1] : "")
        case "name-stash": model.isNamingStash.toggle()
        case "apply": if let stash = model.stashes.first { model.applyStash(stash) }
        case "drop": if let stash = model.stashes.first { model.confirmDrop(stash) }
        case "write": // 作業ツリーのファイルを、アプリの外から書き換える
            if let path = model.worktreePath { try? Data("外で編集\n".utf8).write(to: URL(fileURLWithPath: path + "/" + parts[1])) }
        case "branch": if let head = model.refs.locals.first(where: \.isHead) { model.select(sidebar: .ref(head.refName)) }
        case "fetch": model.reload()
        case "pull": model.pull()
        case "push": model.push(force: false)
        case "force-push": model.push(force: true)
        case "stop": model.stopRemoteAction()
        case "abort": model.abortRebase()
        case "other": // 確認の、もう 1 つのボタン
            let action = model.confirmation?.alternative?.action
            model.confirmation = nil
            action?()
        case "ok":
            let action = model.confirmation?.action
            model.confirmation = nil
            action?()
        default: return false
        }
        return true
    }

    private static func state() -> String {
        let responder = NSApp.windows.first { $0.frame.width > 800 }?.firstResponder as? NSView
        let pane = PaneController.current?.splitViewItems.firstIndex { responder?.isDescendant(of: $0.viewController.view) == true }
        let model = AppModel.shared
        let staged = model.files.map { $0.changes.count == 2 ? "−" : $0.staged != nil ? "✓" : "□" }.joined()
        let field = (responder as? MessageTextView).map { "\($0.field)" } ?? ""
        return "ペイン\(pane.map { "\($0 + 1)" } ?? "?")\(field) 選択\(model.selectedPaths.count) 場所=\(model.worktree?.title ?? "") 項目=\(model.sidebarItem) 見出し=\(PaneFocus.shared.cursors) コミット=\(model.commit?.subject ?? "") ファイル=\(model.filePath ?? "") \(staged) 入力=\(model.commitMessage.debugDescription) amend=\(model.isAmending) HEAD=\(model.status.head?.prefix(7) ?? "なし") ↑\(model.status.ahead)↓\(model.status.behind) 上流=\(model.status.upstream ?? "なし") 実行中=\(model.remoteAction.map { "\($0)" } ?? "") スタッシュ=\(model.stashes.map(\.message)) 通知=\(model.toast ?? "") Rebase=\(model.status.rebase.map { "\($0.branch ?? "")\($0.step)/\($0.total) 競合\(model.status.conflictCount)" } ?? "") 確認=\(model.confirmation?.title ?? "") エラー=\(model.errorMessage ?? "")"
    }

    private static func send(_ name: String, isRepeat: Bool = false, releases: Bool = true) {
        let arrows: [String: (Int, UInt16)] = ["up": (NSUpArrowFunctionKey, 126), "down": (NSDownArrowFunctionKey, 125),
                                               "left": (NSLeftArrowFunctionKey, 123), "right": (NSRightArrowFunctionKey, 124)]
        guard let window = NSApp.windows.first(where: { $0.frame.width > 800 }) else { return }
        var text = "", code: UInt16 = 0, flags: NSEvent.ModifierFlags = []
        let base = name.hasPrefix("opt-") ? String(name.dropFirst(4)) : name
        if base != name { flags.insert(.option) }
        if let (scalar, keyCode) = arrows[base] {
            (text, code) = (String(UnicodeScalar(scalar)!), keyCode)
            flags.formUnion([.numericPad, .function])
        } else if name == "space" { (text, code) = (" ", 49)
        } else if name == "return" { (text, code) = ("\r", 36)
        } else if name == "all" {
            (text, code, flags) = ("a", 0, .command)
        } else if name == "undo" { (text, code, flags) = ("z", 6, .command)
        } else if name == "redo" { (text, code, flags) = ("Z", 6, [.command, .shift])
        } else if name == "cmd-return" { (text, code, flags) = ("\r", 36, .command)
        } else if name == "cmd4" { (text, code, flags) = ("4", 21, .command)
        } else if name == "cmd1" { (text, code, flags) = ("1", 18, .command)
        } else { return }
        for type in releases ? [NSEvent.EventType.keyDown, .keyUp] : [.keyDown] {
            // ⌘ と組み合わせるキーは、実際のキーボードと同じ文字になるよう CGEvent から作る
            if flags.contains(.command), type == .keyDown, let key = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true) {
                key.flags = flags.contains(.shift) ? [.maskCommand, .maskShift] : .maskCommand
                if let event = NSEvent(cgEvent: key) {
                    let handled = window.performKeyEquivalent(with: event) || NSApp.mainMenu?.performKeyEquivalent(with: event) == true
                    if !handled { print("キーが届きません：\(name) \(event.charactersIgnoringModifiers ?? "")") }
                    continue
                }
            }
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text,
                                            charactersIgnoringModifiers: text, isARepeat: isRepeat && type == .keyDown, keyCode: code) {
                NSApp.sendEvent(event)
            }
        }
    }

    private static func save(_ path: String) {
        guard let view = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 800 })?.contentView?.superview,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { print("撮影できません：\(path)"); return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
}
#endif
