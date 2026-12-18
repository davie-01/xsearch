import AppKit
import Catalog
import NameEngine
import XSearchCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var names: NameService!
    /// Content indexer in IndexService.xpc (in-process without the bundled service).
    private var indexer: IndexServiceClient?
    private let power = PowerState()
    private var rebuildingNames = false
    private let contentStatusItem = NSMenuItem(title: L("内容索引：正在打开"), action: nil, keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: L("暂停内容索引"), action: nil, keyEquivalent: "")
    private let updateNowItem = NSMenuItem(title: L("立即更新索引"), action: nil, keyEquivalent: "")
    private var usage: UsageStore?
    private var session: SearchSession!
    private var launcher: LauncherController!
    private var readerWindow: ReaderWindowController?
    /// Recreated with the launcher: it reads through the current session's content searcher.
    private var reader: ReaderWindowController {
        if let readerWindow { return readerWindow }
        let r = ReaderWindowController(searcher: session.content)
        r.onOpenFile = { [weak self] path, id in self?.usage?.recordOpen(path: path, fileId: id) }
        readerWindow = r
        return r
    }

    private var fullWindow: FullWindowController?
    private var full: FullWindowController {
        if let fullWindow { return fullWindow }
        let f = FullWindowController(session: session, usage: usage)
        f.onRead = { [weak self, weak f] hit, expression, n in self?.reader.show(hit, expression: expression, mode: f?.matchMode, startAt: n) }
        f.nameScope = { Preferences.shared.nameScope }
        f.contentScope = { [weak self] in self?.currentContentScope ?? .default }
        f.onOpenScopeSettings = { [weak self] in self?.openSettings(tab: .scope) }
        f.reindex = { [weak self] ids, done in self?.reindex(ids, done: done) ?? done(0) }
        fullWindow = f
        return f
    }

    /// An agent app (LSUIElement) shows no menu bar, but key equivalents such as ⌘W, ⌘C and
    /// ⌘V are still dispatched through `NSApp.mainMenu`: without one, normal windows (full
    /// window, reader, settings) cannot be closed with ⌘W and text fields cannot copy or paste.
    private func installKeyMenu() {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [(String, Selector?, String, NSEvent.ModifierFlags)]) {
            let menu = NSMenu(title: title)
            for (t, action, key, mods) in items {
                let item = NSMenuItem(title: t, action: action, keyEquivalent: key)
                item.keyEquivalentModifierMask = mods
                menu.addItem(item)
            }
            let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            holder.submenu = menu
            main.addItem(holder)
        }
        submenu("XSearch", [(L("退出 XSearch"), #selector(AppDelegate.quit), "q", .command)])
        // Straight to the delegate: through the responder chain a sheet would take it.
        main.items.last?.submenu?.items.first?.target = self
        submenu(L("编辑"), [
            (L("撤销"), Selector(("undo:")), "z", .command), (L("重做"), Selector(("redo:")), "z", [.command, .shift]),
            (L("剪切"), #selector(NSText.cut(_:)), "x", .command), (L("拷贝"), #selector(NSText.copy(_:)), "c", .command),
            (L("粘贴"), #selector(NSText.paste(_:)), "v", .command), (L("全选"), #selector(NSText.selectAll(_:)), "a", .command),
        ])
        submenu(L("窗口"), [
            (L("关闭"), #selector(NSWindow.performClose(_:)), "w", .command),
            (L("最小化"), #selector(NSWindow.performMiniaturize(_:)), "m", .command),
        ])
        NSApp.mainMenu = main
    }

    private var onboarding: OnboardingWindowController?

    @objc func checkForUpdates() { Updater.shared.checkForUpdates() }

    func clearRecents() { usage?.clearOpens() }

    /// First-launch guide (UI-SPEC §6.5); also from the menu bar.
    @objc func showOnboarding() {
        if let onboarding { onboarding.present(); return }
        let model = OnboardingModel(scope: currentContentScope, hotKey: Preferences.shared.hotKey.display)
        model.onFinish = { [weak self] scope in
            Preferences.shared.onboarded = true
            if scope != self?.currentContentScope { self?.applyContentScope(scope) }
        }
        model.onTry = { [weak self] in
            self?.onboarding?.close()
            self?.onboarding = nil
            self?.launcher.show()
        }
        // Dev: XS_ONBOARDING_STEP=0…3 opens a given step (screenshots).
        if let step = env["XS_ONBOARDING_STEP"].flatMap(Int.init) { model.step = step }
        let controller = OnboardingWindowController(model: model)
        onboarding = controller
        controller.present()
        // Extractable files in Downloads, from the name index (still filling on a first launch).
        let count = { [weak self, weak model] in
            guard let self, let model else { return }
            let exts = ContentType.allCases.flatMap(\.extensions).joined(separator: ";")
            model.downloadsCount = self.names.search(NameQuery.parse("dir:~/Downloads ext:\(exts)", home: NSHomeDirectory()), limit: 0).total
        }
        count()
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { count() }
    }

    /// Callbacks shared by every launcher instance (startup and index rebuild).
    private func wireLauncher() {
        launcher.onVisibilityChange = { [weak self] in self?.refreshStatusIfShown() }
        launcher.openSettings = { [weak self] in self?.openSettings(tab: .scope) }
        launcher.openDiagnostics = { [weak self] in self?.openSettings(tab: .diagnostics) }
        launcher.onRead = { [weak self] hit, expression, n, live in self?.reader.show(hit, expression: expression, live: live, startAt: n) }
        launcher.onExpand = { [weak self] text, mode in self?.full.show(text: text, mode: mode) }
        launcher.reindex = { [weak self] ids, done in self?.reindex(ids, done: done) ?? done(0) }
        readerWindow?.close()
        readerWindow = nil
        fullWindow?.close()
        fullWindow = nil
    }
    private var hotKey: HotKey!
    private var statusItem: NSStatusItem!
    private var settings: SettingsWindowController?
    private let indexStatusItem = NSMenuItem(title: L("文件名索引：正在打开"), action: nil, keyEquivalent: "")
    private let hotKeyItem = NSMenuItem(title: L("打开搜索"), action: #selector(showLauncher), keyEquivalent: "")
    private var hotKeyConflict = false

    /// Development overrides: XS_DATA_DIR (data directory), XS_NAME_ROOTS (comma-separated scan
    /// roots). Used for smoke tests that must not touch the real index or protected folders.
    private let env = ProcessInfo.processInfo.environment
    private var dataDirectory: URL { env["XS_DATA_DIR"].map { URL(fileURLWithPath: $0) } ?? Preferences.dataDirectory }
    private var nameScope: NameScope {
        guard let roots = env["XS_NAME_ROOTS"] else { return Preferences.shared.nameScope }
        var s = NameScope.default
        s.wholeDisk = false
        s.folders = roots.split(separator: ",").map(String.init)
        s.excludes = ["node_modules", ".git"]
        return s
    }

    /// XS_CONTENT_ROOTS (comma-separated) overrides the content scope for development.
    private var contentScope: ContentScope {
        guard let roots = env["XS_CONTENT_ROOTS"] else { return Preferences.shared.contentScope }
        return ContentScope(folders: roots.split(separator: ",").map(String.init))
    }

    /// Starts IndexService (in-process, own queue) with the bundled extraction worker.
    /// Starts IndexService.xpc (warm-up at launch) with the bundled extraction worker.
    private func startIndexer() {
        let worker = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("xs-extract")
        let ix = IndexServiceClient(dataDirectory: dataDirectory, worker: worker)
        ix.onError = { [weak self] message in self?.contentStatusItem.title = L("内容索引出错：%@", "\(message.prefix(60))") }
        ix.onUpdate = { [weak self] in self?.showContentStatus() }
        ix.maxFileBytes = contentScope.maxFileBytes
        ix.setPaused(Preferences.shared.contentIndexingPaused)
        ix.setMode(effectiveIndexingMode)
        names.onContentTasks = { [weak ix] in
            Task { @MainActor in ix?.wake() }
        }
        session.content.maxFileBytes = contentScope.maxFileBytes
        ix.start()
        indexer = ix
        session.content.indexPath = { [ix] in ix.indexPath }
        session.contentStats = { [weak ix] in
            guard let st = ix?.status else { return ContentStats() }
            return ContentStats(indexed: st.indexed, pending: st.pending, failed: st.failed, paused: st.paused)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        power.onChange = { [weak self] in self?.applyIndexingMode() }
        power.start()
        MemberOpener.removeOldExtractions()
        let data = dataDirectory
        IndexFiles.removeRetired(in: data)
        // A first launch has no catalog yet; installs that predate the guide skip it.
        let fresh = !FileManager.default.fileExists(atPath: data.appendingPathComponent("catalog.sqlite").path)
        names = NameService(directory: data)
        usage = try? UsageStore(directory: data)
        session = SearchSession(names: names, usage: usage)
        launcher = LauncherController(session: session, usage: usage)
        wireLauncher()
        session.onAppsLoaded = { [weak self] in self?.launcher.appsDidLoad() }
        session.refreshApps()

        names.onStatus = { [weak self] _ in
            Task { @MainActor in self?.statusChanged() }
        }
        names.start(scope: nameScope, content: contentScope)
        startIndexer()
        NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatusIfShown() }
        }

        buildStatusItem()
        installKeyMenu()
        Updater.shared.checkAtLaunchIfWanted()
        // Dev: XS_CHECK_UPDATES=1 checks right away (update flow tests).
        if env["XS_CHECK_UPDATES"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { Updater.shared.checkForUpdates() }
        }
        hotKey = HotKey { [weak self] time in self?.hotKeyPressed(at: time) }
        registerHotKey(Preferences.shared.hotKey)
        if env["XS_ONBOARDING"] == "1" || (!Preferences.shared.onboarded && fresh) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.showOnboarding() }
        } else if !Preferences.shared.onboarded {
            Preferences.shared.onboarded = true
        }
        PerfLog.watchMainThread()
        // Dev: XS_TYPE="in wp |a|⌫" types into the launcher key by key (performance checks);
        // "|" separates 150 ms steps, "⌫" deletes one character.
        if let keys = env["XS_TYPE"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.launcher.typeForTesting(keys) }
        }
        // Development: show the launcher with a query (screenshots, UI checks).
        if let text = env["XS_LAUNCHER_TEXT"] {
            let delay = env["XS_LAUNCHER_DELAY"].flatMap(Double.init) ?? 1.5
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.launcher.show(text: text) }
        }
        // Dev: open a settings tab directly (XS_SETTINGS_TAB=搜索语法).
        if let tab = env["XS_SETTINGS_TAB"].flatMap(SettingsTab.init(rawValue:)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.openSettings(tab: tab) }
        }
        // Dev: XS_REBUILD_NAMES=1 rebuilds the name index shortly after launch, as the settings do.
        if env["XS_REBUILD_NAMES"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.rebuildNameIndex() }
        }
        // Dev: open the full window directly (XS_FULL_MODE=content for content mode).
        if let text = env["XS_FULL_TEXT"] {
            let mode: Preferences.Mode = env["XS_FULL_MODE"] == "content" ? .content : .name
            let reader = env["XS_READER"] != nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.full.openFirstInReader = reader
                self?.full.show(text: text, mode: mode)
                // Dev: XS_QUICKLOOK=1 opens the Quick Look panel on the first result, as space would.
                if ProcessInfo.processInfo.environment["XS_QUICKLOOK"] == "1" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self?.full.toggleQuickLook() }
                }
            }
        }
    }

    /// 退出 XSearch (menu bar, ⌘Q). A sheet on a window (Settings › 查看失败的文件) took the
    /// plain `terminate:` and nothing happened: sheets are closed first, then the app quits.
    @objc func quit() {
        for window in NSApp.windows {
            while let sheet = window.attachedSheet { window.endSheet(sheet) }
        }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        indexer?.stop()
        names.shutdown()
    }

    /// Reopening the app (e.g. from Finder) shows the launcher.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        launcher.show()
        return false
    }

    // MARK: Hotkey

    @discardableResult
    func registerHotKey(_ combo: HotKey.Combo) -> Bool {
        let ok = hotKey.register(combo)
        hotKeyConflict = !ok
        hotKeyItem.title = ok ? L("打开搜索") : L("快捷键 %@ 已被占用，点此修改", "\(combo.display)")
        hotKeyItem.action = ok ? #selector(showLauncher) : #selector(openGeneralSettings)
        hotKeyItem.keyEquivalent = ""
        if ok { hotKeyItem.toolTip = combo.display }
        updateHotKeyHint(ok ? combo : nil)
        if !ok {
            let alert = NSAlert()
            alert.messageText = L("快捷键 %@ 已被其他应用占用", "\(combo.display)")
            alert.informativeText = L("可以在设置中改用其他组合键，或者从菜单栏图标打开搜索。")
            alert.addButton(withTitle: L("打开设置"))
            alert.addButton(withTitle: L("稍后"))
            NSApp.activate()
            if alert.runModal() == .alertFirstButtonReturn { openSettings(tab: .general) }
        }
        return ok
    }

    private func updateHotKeyHint(_ combo: HotKey.Combo?) {
        let title = hotKeyItem.title
        guard let combo else { hotKeyItem.attributedTitle = nil; return }
        let s = NSMutableAttributedString(string: title + "\t")
        s.append(NSAttributedString(string: combo.display, attributes: [.foregroundColor: NSColor.secondaryLabelColor]))
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: 260)]
        s.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: s.length))
        hotKeyItem.attributedTitle = s
    }

    // MARK: Menu bar (UI-SPEC §6.6)

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Template: the system colours it for the menu bar. Not bundled under `swift run`.
        let symbol = Bundle.main.image(forResource: "XSearchTemplate-18") ?? NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "XSearch")
        symbol?.isTemplate = true
        symbol?.accessibilityDescription = "XSearch"
        statusItem.button?.image = symbol
        let menu = NSMenu()
        menu.delegate = self
        indexStatusItem.isEnabled = false
        menu.addItem(indexStatusItem)
        contentStatusItem.isEnabled = false
        menu.addItem(contentStatusItem)
        pauseItem.target = self
        pauseItem.action = #selector(togglePause)
        menu.addItem(pauseItem)
        updateNowItem.target = self
        updateNowItem.action = #selector(updateNow)
        menu.addItem(updateNowItem)
        updatePauseItem()
        menu.addItem(.separator())
        hotKeyItem.target = self
        menu.addItem(hotKeyItem)
        let update = NSMenuItem(title: L("检查更新…"), action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        menu.addItem(update)
        let guide = NSMenuItem(title: L("使用引导…"), action: #selector(showOnboarding), keyEquivalent: "")
        guide.target = self
        menu.addItem(guide)
        let prefs = NSMenuItem(title: L("设置…"), action: #selector(openGeneralSettings), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("退出 XSearch"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusMenu = menu
        // Left click summons the launcher (like the hot key); right click (or Control-click)
        // opens the menu. On mouse down: the launcher's own click-elsewhere dismissal must not
        // run first and turn a "hide" into a "show".
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        statusChanged()
    }

    private var statusMenu: NSMenu!

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseDown || event?.modifierFlags.contains(.control) == true {
            // Opened once the button's own mouse tracking has ended. Opened from inside it, the
            // menu took the mouse-up the button was waiting for: the main thread stayed in that
            // tracking loop after the menu closed, and the hot key and quit went unanswered
            // until the next click on the icon.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Attached only while it shows, so a left click never opens it.
                    self.statusItem.menu = self.statusMenu
                    self.statusItem.button?.performClick(nil)
                }
            }
        } else {
            launcher.toggle()
        }
    }

    /// The open menu shows the content figures live; closed, it costs nothing.
    func menuWillOpen(_ menu: NSMenu) {
        beginViewing(.menu)
        indexer?.refresh()
        statusChanged()
        if menu === statusMenu { statusMenuOpen = (ProcessInfo.processInfo.systemUptime, nil) }
    }

    func menuDidClose(_ menu: NSMenu) {
        endViewing(.menu)
        if menu === statusMenu {
            statusItem.menu = nil
            statusMenuOpen?.closed = ProcessInfo.processInfo.systemUptime
        }
    }

    /// When the status menu last opened and closed (system uptime, like event times).
    private var statusMenuOpen: (opened: TimeInterval, closed: TimeInterval?)?

    /// The hot key is not handled while the status menu is open: its event waits in the queue
    /// (the menu's tracking loop leaves it there) and used to open the launcher once the menu
    /// was dismissed with Esc or a click elsewhere. Pressed while the menu showed, it is dropped.
    private func hotKeyPressed(at time: TimeInterval) {
        if let open = statusMenuOpen, time >= open.opened, time <= (open.closed ?? .infinity) { return }
        launcher.toggle()
    }

    /// Status is pushed, not polled: the name index's from this process (`onStatus`), the
    /// content index's by IndexService — progress only while a viewer observes (below), the
    /// instance readers open and pause / error always. What comes into view pulls once.
    private func refreshStatusIfShown() {
        guard launcher?.isVisible == true || NSApp.windows.contains(where: { $0.isVisible && $0.canBecomeMain }) else { return }
        indexer?.refresh()
        statusChanged()
    }

    // MARK: Content index viewers

    /// What shows the content index's figures live: the open menu, Settings › 索引范围 in view
    /// (with its folders). While any is there, IndexService counts and reports about once a
    /// second; with none, it counts nothing and sends no progress.
    enum ContentViewer: Hashable { case menu, settings }
    private var contentViewers: [ContentViewer: [String]] = [:]
    private var viewerRenewal: Timer?
    /// Well inside `IndexServiceClient.observationLease`.
    static let observationRenewal: TimeInterval = 5

    func beginViewing(_ viewer: ContentViewer, folders: [String] = []) {
        let changed = contentViewers[viewer] != folders
        contentViewers[viewer] = folders
        if viewerRenewal == nil {
            // Common modes: it keeps renewing while the menu tracks the mouse.
            let t = Timer(timeInterval: Self.observationRenewal, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.renewViewing() }
            }
            RunLoop.main.add(t, forMode: .common)
            viewerRenewal = t
            renewViewing()
        } else if changed {
            renewViewing()
        }
    }

    func endViewing(_ viewer: ContentViewer) {
        guard contentViewers.removeValue(forKey: viewer) != nil else { return }
        if contentViewers.isEmpty {
            viewerRenewal?.invalidate()
            viewerRenewal = nil
            indexer?.stopObserving()
        } else {
            renewViewing()
        }
    }

    private func renewViewing() {
        let folders = contentViewers.values.flatMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        indexer?.observe(folders: folders)
    }

    private func statusChanged() {
        let st = names.status
        indexStatusItem.title = ContentStatusText.nameLine(st)
        // The content line follows the name index's phase (正在核对文件); its figures come
        // from the service (`showContentStatus`).
        updateContentStatusItem()
        launcher?.updateStatus()
        settings?.refresh()
    }

    private func showContentStatus() {
        updatePauseItem()
        updateContentStatusItem()
        launcher?.updateStatus()
        settings?.refresh()
    }

    /// The catalog is listing folders, so content tasks may still be on their way.
    var contentChecking: Bool {
        if case .scanning = names.status.phase { return true }
        return false
    }

    private func updateContentStatusItem() {
        guard let st = indexer?.status else { return }
        var text = ContentStatusText.summary(st, paused: contentIndexingPaused, checking: contentChecking, hasFolders: !contentScope.folders.isEmpty)
        if ContentStatusText.recent(st) != nil, !st.working {
            text += " · " + (st.roundRemovalsOnly ? L("刚刚移除 %@ 个", Theme.count(st.roundDone)) : L("刚刚完成 %@ 个", Theme.count(st.roundDone)))
        }
        contentStatusItem.title = L("内容索引：%@", text)
    }

    // MARK: Actions

    @objc func showLauncher() { launcher.show() }

    @objc func openGeneralSettings() { openSettings(tab: .general) }

    func openSettings(tab: SettingsTab) {
        if settings == nil {
            settings = SettingsWindowController(names: names, delegate: self)
        }
        settings?.show(tab: tab)
    }

    func applyScope(_ scope: NameScope) {
        Preferences.shared.nameScope = scope
        names.setScope(scope)
    }

    func applyContentScope(_ scope: ContentScope) {
        Preferences.shared.contentScope = scope
        names.setContentScope(scope)
        indexer?.setMaxFileBytes(scope.maxFileBytes)
        session.content.maxFileBytes = scope.maxFileBytes
    }

    var currentContentScope: ContentScope { contentScope }

    /// Settings › 隐私与数据 › 重建内容索引: new instance in the background, switch when caught up.
    func rebuildContentIndex() {
        indexer?.rebuildContentIndex()
        statusChanged()
    }
    var contentStatus: ContentIndexer.Status? { indexer?.status }

    /// Menu bar and Settings › 索引范围: pause or resume content extraction (ARCHITECTURE §9.2).
    /// The setting persists; file changes keep queueing while paused and are extracted on resume.
    /// The name index keeps updating: it is cheap and name search depends on it.
    var contentIndexingPaused: Bool { Preferences.shared.contentIndexingPaused }

    func setContentIndexingPaused(_ paused: Bool) {
        Preferences.shared.contentIndexingPaused = paused
        indexer?.setPaused(paused)
        updatePauseItem()
        statusChanged()
    }

    @objc private func togglePause() { setContentIndexingPaused(!contentIndexingPaused) }

    /// Settings › 内容索引 › 索引速度 (IndexingMode), after the power policy.
    var effectiveIndexingMode: IndexingMode {
        // Dev / benchmarks (scripts/bench-indexing-mode.sh): XS_INDEXING_MODE fixes the mode.
        if let forced = env["XS_INDEXING_MODE"].flatMap(IndexingMode.init) { return forced }
        return Preferences.shared.indexingMode.effective(onBattery: power.onBattery, lowPower: power.lowPower)
    }

    /// Why the mode in effect differs from the chosen one, for Settings; nil when it does not.
    var indexingModeNote: String? {
        let chosen = Preferences.shared.indexingMode, now = effectiveIndexingMode
        guard chosen != now else { return nil }
        return power.lowPower ? L("低电量模式下按“节能”运行") : L("使用电池时按“均衡”运行")
    }

    func setIndexingMode(_ mode: IndexingMode) {
        Preferences.shared.indexingMode = mode
        applyIndexingMode()
    }

    private func applyIndexingMode() {
        indexer?.setMode(effectiveIndexingMode)
        settings?.refresh()
    }

    /// 立即更新索引 (menu bar, Settings): every folder in scope is listed again and compared with
    /// the catalog, catching changes FSEvents missed; changed content files are extracted (unless
    /// paused). nil-path variant of `rescan(_:)`.
    @objc func updateNow() { rescan(nil) }

    /// Settings › 索引范围 › 重新扫描 one folder; nil: everything.
    func rescan(_ path: String?) {
        names.rescan(path)
        statusChanged()
    }

    /// 结果右键 › 重新索引此文件: extracted again even if unchanged.
    func reindex(_ fileIds: [Int64], done: @escaping @MainActor @Sendable (Int) -> Void) {
        guard let indexer else { done(0); return }
        indexer.reindex(fileIds: fileIds, done: done)
    }

    /// Settings › 内容索引 › 重试失败的文件.
    func retryFailedExtractions(done: @escaping @MainActor @Sendable (Int) -> Void) {
        guard let indexer else { done(0); return }
        indexer.retryFailed { [weak self] n in
            self?.statusChanged()
            done(n)
        }
    }

    /// Settings › 隐私与数据: sizes by kind, measured off the main thread.
    func measureStorage(_ done: @escaping @MainActor @Sendable (IndexStorage) -> Void) {
        let data = dataDirectory
        DispatchQueue.global(qos: .utility).async {
            let s = IndexStorage.measure(in: data)
            DispatchQueue.main.async { done(s) }
        }
    }

    /// 清除内容索引: paused first, so the emptied index is not filled again until resumed.
    func clearContentIndex(done: @escaping @MainActor () -> Void) {
        setContentIndexingPaused(true)
        guard let indexer else { done(); return }
        indexer.clearContentIndex { [weak self] in
            self?.statusChanged()
            done()
        }
    }

    /// 清除全部索引: content as above; the name index is scanned again at once (name search
    /// needs it, and its scan is quick). Personal data and settings stay.
    func clearAllIndexes() {
        setContentIndexingPaused(true)
        rebuildNameIndex()
    }

    func removeLeftovers(done: @escaping @MainActor @Sendable () -> Void) {
        let data = dataDirectory
        DispatchQueue.global(qos: .utility).async {
            IndexStorage.removeLeftovers(in: data)
            DispatchQueue.main.async { done() }
        }
    }

    private func updatePauseItem() {
        pauseItem.title = contentIndexingPaused ? L("恢复内容索引") : L("暂停内容索引")
    }
    var nameService: NameService { names }

    /// Deletes the rebuildable name index (catalog + snapshot) and scans again. user.sqlite stays.
    func rebuildNameIndex() {
        guard !rebuildingNames else { return }
        rebuildingNames = true
        guard let indexer else { finishNameRebuild(); return }
        contentStatusItem.title = L("内容索引：正在停止…")
        indexer.stopAndConfirm { [weak self] closed in
            guard let self else { return }
            guard closed else {
                // The old writer may still be working: its files stay where they are.
                self.rebuildingNames = false
                indexer.resume()
                let alert = NSAlert()
                alert.messageText = L("暂时无法重建文件名索引")
                alert.informativeText = L("内容索引还在收尾，没有删除任何文件。请稍后再试。")
                NSApp.activate()
                alert.runModal()
                return
            }
            self.finishNameRebuild()
        }
    }

    private func finishNameRebuild() {
        rebuildingNames = false
        names.shutdown()
        let data = dataDirectory
        // File ids are catalog ids: the content index is rebuilt together with the catalog.
        IndexFiles.retire(in: data)
        names = NameService(directory: data)
        names.onStatus = { [weak self] _ in Task { @MainActor in self?.statusChanged() } }
        session = SearchSession(names: names, usage: usage)
        launcher.dispose()
        launcher = LauncherController(session: session, usage: usage)
        wireLauncher()
        session.onAppsLoaded = { [weak self] in self?.launcher.appsDidLoad() }
        session.refreshApps()
        settings?.names = names
        names.start(scope: nameScope, content: contentScope)
        startIndexer()
    }

    var currentHotKey: HotKey.Combo { Preferences.shared.hotKey }

    func changeHotKey(_ combo: HotKey.Combo) -> Bool {
        let previous = Preferences.shared.hotKey
        if hotKey.register(combo) {
            Preferences.shared.hotKey = combo
            hotKeyConflict = false
            hotKeyItem.title = L("打开搜索")
            hotKeyItem.action = #selector(showLauncher)
            updateHotKeyHint(combo)
            return true
        }
        hotKey.register(previous)
        return false
    }
}
