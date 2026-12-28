#if DEBUG
import AppKit

/// 開発時の動作確認用。TENDRIL_SNAPSHOT_DIR を指定して起動すると、主な画面を PNG に書き出して終了する。
/// TENDRIL_SNAPSHOT_WORKTREE で対象の作業場所（パス）を選べる。
/// TENDRIL_SNAPSHOT_APPEARANCE に light か dark を渡すと、外観を固定する。
@MainActor
enum Snapshot {
    static var isRunning: Bool { ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"] != nil }

    static func runIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["TENDRIL_SNAPSHOT_DIR"] else { return }
        let model = AppModel.shared
        if let name = env["TENDRIL_SNAPSHOT_APPEARANCE"] { NSApp.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua) }
        Task {
            func wait() async { try? await Task.sleep(for: .seconds(1.5)) }
            if env["TENDRIL_SNAPSHOT_EARLY"] == "1" { // 起動した直後の表示の移り変わり
                for i in 0..<12 { save(dir + "/early\(i).png"); try? await Task.sleep(for: .milliseconds(80)) }
            }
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
                            seen.insert("\(model.selectedWorktreePath ?? "")|\(model.sidebarItem)|\(PaneFocus.shared.cursors)|\(model.filePath ?? "")")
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
            print("repositories=\(model.repositories.count) commits=\(model.commits.count) error=\(model.failure?.title ?? "なし")")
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
        case "fixup": // fixup=件名の一部
            if let commit = model.commitTargets.fixups.first(where: { $0.subject.contains(parts[1]) }) { model.setDestination(.fixup(commit.sha)) }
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
        case "abort": model.abortOperation()
        case "continue": model.continueOperation()
        case "skip": model.confirmSkip()
        case "cherry-pick", "revert": // cherry-pick=件名,件名：今の履歴から、件名で選ぶ
            let names = parts[1].split(separator: ",").map(String.init)
            model.pick(model.commits.filter { names.contains($0.subject) }, parts[0] == "revert" ? .revert : .cherryPick)
        case "resolve": model.markResolved(model.files)
        case "rebase": // rebase=手元の名前>載せる先の名前
            let names = parts[1].split(separator: ">").map(String.init)
            if let branch = model.refs.locals.first(where: { $0.name == names[0] }),
               let target = (model.refs.locals + model.refs.remotes).first(where: { $0.name == names[1] }) { model.rebase(branch, onto: target) }
        case "activate": model.activate(.ref(parts[1])) // ダブルクリック・Return と同じ
        case "rename": if let branch = model.refs.locals.first(where: { $0.name == parts[1] }) { model.askNewName(of: branch) }
        case "delete-remote": if let branch = model.refs.remotes.first(where: { $0.name == parts[1] }) { model.confirmDeleteRemote(branch) }
        case "delete": if let branch = model.refs.locals.first(where: { $0.name == parts[1] }) { model.deleteBranch(branch) }
        case "upstream": // upstream=手元の名前>リモートの名前。名前が無ければ外す
            let names = parts[1].split(separator: ">", omittingEmptySubsequences: false).map(String.init)
            if let branch = model.refs.locals.first(where: { $0.name == names[0] }) {
                model.setUpstream(of: branch, to: model.refs.remotes.first { $0.name == names[1] })
            }
        case "delete-worktree":
            for repo in model.repositories { for tree in repo.worktrees where tree.title == parts[1] { model.confirmDelete(tree, in: repo) } }
        case "drop-branch", "drop-worktree": // ドロップしたあとの処理だけ
            let branch = (model.refs.locals + model.refs.remotes).first { $0.refName == parts[1] }.map { DragItem.branch($0) }
            guard let item = branch ?? model.commit.map({ .commits([$0]) }) else { print("ありません：\(parts[1])"); return true }
            if parts[0] == "drop-branch" { model.dropOnBranches(item) } else { model.dropOnWorkspace(item) }
        case "submit": if let request = model.newBranch { model.submit(request, name: parts.count > 1 ? parts[1] : request.suggestedName) }
        case "settings":
            let items = NSApp.mainMenu?.items.first?.submenu?.items ?? []
            if let item = items.first(where: { $0.keyEquivalent == "," }), let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
        case "sheet", "window": // シート、または設定の画面を撮る
            let other = parts[0] == "sheet" ? window.attachedSheet : NSApp.windows.first { $0.isVisible && $0.frame.width < 800 && $0.frame.width > 400 }
            guard let sheet = other, let view = sheet.contentView?.superview, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds),
                  let dir = ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"] else { print("シートがありません"); return true }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/" + parts[1] + ".png"))
        case "drag": // 実際のマウスの操作：x,y>x,y（左上から）。落とす先には、ドラッグの通知を直接送る
            let points = parts[1].split(separator: ">").map { $0.split(separator: ",").compactMap { Double($0) } }
            DragProbe.run(from: NSPoint(x: points[0][0], y: points[0][1]), to: NSPoint(x: points[1][0], y: points[1][1]), in: window)
        case "click", "double-click":
            let point = parts[1].split(separator: ",").compactMap { Double($0) }
            DragProbe.click(NSPoint(x: point[0], y: point[1]), count: parts[0] == "click" ? 1 : 2, in: window)
        case "menu": // menu=x,y>項目>項目：右クリックメニューを開いて中身を出し、項目があれば選ぶ。項目の空白は @ と書く
            let parts = parts[1].split(separator: ">").map(String.init), point = parts[0].split(separator: ",").compactMap { Double($0) }
            DragProbe.openMenu(NSPoint(x: point[0], y: point[1]), choosing: parts.dropFirst().map { $0.replacingOccurrences(of: "@", with: " ") }, in: window)
        case "menu-bar": // menu-bar=3：⌘3 のメニュー項目の名前を出して、選ぶ
            for menu in NSApp.mainMenu?.items.compactMap(\.submenu) ?? [] {
                // 開くときと同じ通知を送る。SwiftUI は、メニューの名前をこのときに更新する
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.update()
                guard let index = menu.items.firstIndex(where: { $0.keyEquivalent == parts[1] && $0.keyEquivalentModifierMask == .command }) else { continue }
                print("メニュー ⌘\(parts[1]) \(menu.title) > \(menu.items[index].title)")
                menu.performActionForItem(at: index)
            }
        case "switch": // switch=fix/tax:0,main:50,stage-all:0：作業場所の名前（または操作）と、その前に待つミリ秒。画面の中身の移り変わりを出す
            Task {
                let clock = ContinuousClock(), start = clock.now
                Task {
                    for step in parts[1].split(separator: ",").map({ $0.split(separator: ":") }) {
                        try? await Task.sleep(for: .milliseconds(Int(step[1]) ?? 0))
                        switch step[0] {
                        case "stage-all": model.toggle(model.files)
                        case "delete-first": model.confirmDrop(model.stashes[0])
                        default:
                            if let tree = model.repositories.flatMap(\.worktrees).first(where: { $0.title == step[0] }) { model.select(worktree: tree.path) }
                        }
                    }
                }
                var last = ""
                while clock.now - start < .milliseconds(1500) {
                    let title = model.repositories.flatMap(\.worktrees).first { $0.path == model.selectedWorktreePath }?.title ?? ""
                    let now = "①\(title) 中身=\(model.worktree?.title ?? "") Stash\(model.stashes.count) Branch\(model.refs.locals.count) ファイル\(model.files.map(\.path)) 差分\(model.fileDiffs == nil ? "なし" : "あり") 確認\(model.confirmation == nil ? "なし" : "あり")"
                    if now != last { print("  移り変わり \((clock.now - start) / .milliseconds(1)) \(now)"); last = now }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
        case "divider": // divider=0:300：境目を動かす
            let v = parts[1].split(separator: ":").compactMap { Double($0) }
            PaneController.current?.splitView.setPosition(v[1], ofDividerAt: Int(v[0]))
        case "full-screen":
            // 手前にないと、フルスクリーンに入れないことがある
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
            window.toggleFullScreen(nil)
            Task { // 移行の途中で、バーを塗る部品がどうなっているかを出す
                let clock = ContinuousClock(), start = clock.now
                var last = ""
                @MainActor func fills(_ view: NSView) -> [NSView] { (view.className == "NSTitlebarBackgroundView" ? [view] : []) + view.subviews.flatMap(fills) }
                while clock.now - start < .milliseconds(2400) {
                    let now = NSApp.windows.filter(\.isVisible).map { w in
                        "\(w.className)(\(Int(w.frame.width))) " + (w.contentView?.superview.map(fills) ?? []).map { "\(ObjectIdentifier($0).hashValue % 9973)\($0.isHiddenOrHasHiddenAncestor ? "隠" : "塗")\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ",")
                    }.joined(separator: " / ") + " full=\(window.styleMask.contains(.fullScreen)) 余白=\(window.contentView?.safeAreaInsets.top ?? 0)"
                    if now != last { print("  バー \(Int((clock.now - start) / .milliseconds(1))) \(now)"); last = now }
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        case "windows": // フルスクリーンでは、ツールバーが別のウインドウになる
            print("マウス \(NSEvent.mouseLocation) メニューバー=\(NSMenu.menuBarVisible())")
            for (i, w) in NSApp.windows.enumerated() where w.isVisible {
                print("ウインドウ\(i) \(type(of: w)) \(w.frame) 上の余白=\(w.contentView?.safeAreaInsets.top ?? 0)")
                guard let dir = ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"], let view = w.contentView?.superview,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/window\(i).png"))
            }
        case "copy-text": // ⌘C でコピーされる文字。クリップボードは変えない
            let table = window.firstResponder as? PaneTableView
            print("コピー \(table.map { $0.copyText?($0.selectedRowIndexes) ?? "" } ?? "（表ではありません）")")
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
        return "ペイン\(pane.map { "\($0 + 1)" } ?? "?")\(field) 選択\(model.selectedPaths.count) 場所=\(model.worktree?.title ?? "") 項目=\(model.sidebarItem) 見出し=\(PaneFocus.shared.cursors) コミット=\(model.commit?.subject ?? "") ファイル=\(model.filePath ?? "") \(staged) 入力=\(model.commitMessage.debugDescription) amend=\(model.isAmending) 入れる先=\(model.fixupTarget?.subject ?? "") 候補=\(model.commitTargets.fixups.map(\.subject)) HEAD=\(model.status.head?.prefix(7) ?? "なし") ↑\(model.status.ahead)↓\(model.status.behind) 上流=\(model.status.upstream ?? "なし") 実行中=\(model.remoteAction.map { "\($0)" } ?? "") スタッシュ=\(model.stashes.map(\.message)) 通知=\(model.toast.map { "\($0.text)（\($0.kind)）" } ?? "") 途中=\(model.status.operation.map { "\($0.kind) \($0.branch ?? "")\($0.step)/\($0.total) 競合\(model.status.conflictCount)" } ?? "") 作業場所=\(model.repository?.worktrees.map { $0.title + ($0.isMissing ? "（なし）" : "") } ?? []) 題名=\(NSApp.windows.first { $0.frame.width > 800 }?.subtitle ?? "") シート=\(model.newBranch.map { "\($0.source.text)→\($0.suggestedName)\($0.makesWorktree ? "＋Worktree" : "")" } ?? "") ドラッグ=\(model.dragged?.text ?? "") 確認=\(model.confirmation.map { "\($0.title) \($0.message) [\($0.button)][\($0.alternative?.button ?? "")]" } ?? "") エラー=\(model.failure.map { "〔\($0.title)〕\($0.message)\($0.offersTerminal ? "［ターミナル］" : "")" } ?? "")"
    }

    private static func send(_ name: String, isRepeat: Bool = false, releases: Bool = true) {
        let arrows: [String: (Int, UInt16)] = ["up": (NSUpArrowFunctionKey, 126), "down": (NSDownArrowFunctionKey, 125),
                                               "left": (NSLeftArrowFunctionKey, 123), "right": (NSRightArrowFunctionKey, 124)]
        guard let window = NSApp.windows.first(where: { $0.frame.width > 800 }) else { return }
        var text = "", code: UInt16 = 0, flags: NSEvent.ModifierFlags = []
        let base = name.hasPrefix("opt-") ? String(name.dropFirst(4)) : name.hasPrefix("shift-") ? String(name.dropFirst(6)) : name
        if base != name { flags.insert(name.hasPrefix("opt-") ? .option : .shift) }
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

/// マウスの操作を、アプリの中だけで再現する。実際のカーソルは動かさない
@MainActor
private enum DragProbe {
    /// 左上からの位置を、ウインドウの座標にする
    private static func location(_ point: NSPoint, _ window: NSWindow) -> NSPoint {
        NSPoint(x: point.x, y: window.frame.height - point.y)
    }
    private static func event(_ type: NSEvent.EventType, _ location: NSPoint, _ count: Int, _ window: NSWindow) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)!
    }

    private static var menuObserver: NSObjectProtocol?
    static func openMenu(_ point: NSPoint, choosing titles: [String], in window: NSWindow) {
        chooseFromNextMenu(titles)
        NSApp.postEvent(event(.rightMouseDown, location(point, window), 1, window), atStart: false)
    }
    /// 次に開いたメニューの中身を出し、項目を選ぶ。項目が無ければ閉じるだけ
    static func chooseFromNextMenu(_ titles: [String]) {
        menuObserver = NotificationCenter.default.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let object = note.object
            MainActor.assumeIsolated {
                guard let menu = object as? NSMenu, let current = menuObserver else { return }
                NotificationCenter.default.removeObserver(current); menuObserver = nil
                print("メニュー " + describe(menu))
                menu.cancelTrackingWithoutAnimation()
                var target: NSMenu? = menu
                for title in titles {
                    guard let menu = target, let index = menu.items.firstIndex(where: { $0.title == title }) else { return print("ありません：\(title)") }
                    if let next = menu.items[index].submenu { target = next } else { menu.performActionForItem(at: index) }
                }
            }
        }
    }
    private static func save(_ icon: NSImage, _ name: String) {
        guard let dir = ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"], let data = icon.tiffRepresentation else { return }
        try? NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/icon-" + name + ".png"))
    }
    private static func isRed(_ item: NSMenuItem) -> Bool {
        guard let title = item.attributedTitle, title.length > 0,
              let color = (title.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB) else { return false }
        return color.redComponent > 0.8 && color.greenComponent < 0.5
    }
    private static func describe(_ menu: NSMenu) -> String {
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        return "[" + menu.items.map { item in
            item.isSeparatorItem ? "--" : (item.state == .on ? "✓" : "") + (isRed(item) ? "赤:" : "") + (item.image.map { icon in save(icon, item.title); return "🖼\(Int(icon.size.width)) " } ?? "") + item.title + (item.isEnabled ? "" : "（無効）") + (item.submenu.map(describe) ?? "")
        }.joined(separator: " | ") + "]"
    }

    static func click(_ point: NSPoint, count: Int, in window: NSWindow) {
        let location = location(point, window)
        Task {
            for i in 1...count {
                NSApp.postEvent(event(.leftMouseDown, location, i, window), atStart: false)
                try? await Task.sleep(for: .milliseconds(30))
                NSApp.postEvent(event(.leftMouseUp, location, i, window), atStart: false)
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    static func run(from start: NSPoint, to end: NSPoint, in window: NSWindow) {
        let from = location(start, window), to = location(end, window)
        for step in 1...4 { NSApp.postEvent(event(.leftMouseDragged, NSPoint(x: from.x + Double(step) * 6, y: from.y - Double(step) * 2), 1, window), atStart: false) }
        NSApp.sendEvent(event(.leftMouseDown, from, 1, window))
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            print("  つかんだもの：\(AppModel.shared.dragged?.text ?? "なし")")
            guard AppModel.shared.dragged != nil else { return }
            let info = FakeDrag(window: window, location: to)
            // 落とす先として登録されているビューを、上から順に探す
            var found: [NSView] = []
            @MainActor func search(_ view: NSView) {
                if !view.registeredDraggedTypes.isEmpty, view.convert(view.bounds, to: nil).contains(to) { found.append(view) }
                view.subviews.forEach(search)
            }
            if let root = window.contentView?.superview { search(root) }
            guard let view = found.last else {
                NSApp.postEvent(event(.leftMouseUp, to, 1, window), atStart: false)
                return print("  落とせる場所がありません")
            }
            // 同じドラッグのまま、一度外へ出て戻る
            if ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_LEAVE"] != nil {
                for _ in 1...2 {
                    let operation = view.draggingEntered(info)
                    _ = view.draggingUpdated(info)
                    print("  入った：受け付け=\(operation != []) 説明=\(DropTip.shared.text ?? "なし")")
                    try? await Task.sleep(for: .milliseconds(150))
                    view.draggingExited(info)
                    try? await Task.sleep(for: .milliseconds(150))
                    print("  出た：説明=\(DropTip.shared.text ?? "なし") つかんだもの=\(AppModel.shared.dragged?.text ?? "なし")")
                }
                view.draggingEnded(info)
                NSApp.postEvent(event(.leftMouseUp, to, 1, window), atStart: false)
                return
            }
            let operation = view.draggingEntered(info)
            _ = view.draggingUpdated(info)
            print("  落とす先：\(type(of: view)) 受け付け=\(operation != []) 説明=\(DropTip.shared.text ?? "なし")")
            try? await Task.sleep(for: .milliseconds(150))
            if let dir = ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"], let root = window.contentView?.superview,
               let rep = root.bitmapImageRepForCachingDisplay(in: root.bounds) {
                root.cacheDisplay(in: root.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/drag.png"))
            }
            if let dir = ProcessInfo.processInfo.environment["TENDRIL_SNAPSHOT_DIR"], let tip = DropTip.shared.view, let rep = tip.bitmapImageRepForCachingDisplay(in: tip.bounds) {
                tip.cacheDisplay(in: tip.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/tip.png"))
            }
            if operation != [], view.prepareForDragOperation(info) { print("  落とした：\(view.performDragOperation(info))") } else { view.draggingExited(info) }
            NSApp.postEvent(event(.leftMouseUp, to, 1, window), atStart: false)
        }
    }
}

private final class FakeDrag: NSObject, NSDraggingInfo {
    let window: NSWindow, location: NSPoint
    let draggingPasteboard = NSPasteboard(name: .init("tendril.probe"))
    @MainActor init(window: NSWindow, location: NSPoint) {
        (self.window, self.location) = (window, location)
        draggingPasteboard.clearContents()
        draggingPasteboard.setString("probe", forType: .string)
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}
#endif
