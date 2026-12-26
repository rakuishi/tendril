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
                model.toggleSelectedFile(); await wait()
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
                    } else { send(key) }
                    try? await Task.sleep(for: .milliseconds(500))
                    print(key.padding(toLength: 8, withPad: " ", startingAt: 0), state())
                    if key == "shot" { save(dir + "/keys.png") }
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

    private static func state() -> String {
        let responder = NSApp.windows.first { $0.frame.width > 800 }?.firstResponder as? NSView
        let pane = PaneController.current?.splitViewItems.firstIndex { responder?.isDescendant(of: $0.viewController.view) == true }
        let model = AppModel.shared
        let staged = model.files.map { $0.changes.count == 2 ? "−" : $0.staged != nil ? "✓" : "□" }.joined()
        return "ペイン\(pane.map { "\($0 + 1)" } ?? "?") 場所=\(model.worktree?.title ?? "") 項目=\(model.sidebarItem) 見出し=\(PaneFocus.shared.cursors) コミット=\(model.commit?.subject ?? "") ファイル=\(model.filePath ?? "") \(staged)"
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
        } else if name == "cmd1" { (text, code, flags) = ("1", 18, .command)
        } else { return }
        for type in releases ? [NSEvent.EventType.keyDown, .keyUp] : [.keyDown] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: text,
                                            charactersIgnoringModifiers: text, isARepeat: isRepeat && type == .keyDown, keyCode: code) { NSApp.sendEvent(event) }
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
