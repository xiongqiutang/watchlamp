import AppKit
import ServiceManagement

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(_ title: String, checked: Bool = false, enabled: Bool = true, handler: @escaping @MainActor () -> Void = {}) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
        isEnabled = enabled
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @MainActor @objc private func fire() { handler() }
}

/// The Sound menu's volume slider: 10% to 400% on a decibel scale, so 100% sits near the middle.
final class VolumeItem: NSMenuItem {
    private let slider = NSSlider()
    private let value = NSTextField(labelWithString: "")
    private let handler: @MainActor (Double, Bool) -> Void   // the gain, and whether the drag has ended

    init(_ title: String, gain: Double, rtl: Bool, handler: @escaping @MainActor (Double, Bool) -> Void) {
        self.handler = handler
        super.init(title: title, action: nil, keyEquivalent: "")
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 50))
        let caption = NSTextField(labelWithString: title)
        caption.font = .menuFont(ofSize: 0)
        value.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        value.textColor = .secondaryLabelColor
        caption.frame = NSRect(x: rtl ? 96 : 20, y: 27, width: 144, height: 17)
        value.frame = NSRect(x: rtl ? 20 : 166, y: 27, width: 74, height: 17)
        caption.alignment = rtl ? .right : .left
        value.alignment = rtl ? .left : .right
        slider.frame = NSRect(x: 18, y: 4, width: 224, height: 21)
        slider.minValue = -20
        slider.maxValue = 20 * log10(4)
        slider.numberOfTickMarks = 9
        slider.doubleValue = 20 * log10(min(max(gain, 0.1), 4))
        slider.userInterfaceLayoutDirection = rtl ? .rightToLeft : .leftToRight
        slider.target = self
        slider.action = #selector(slid)
        [caption, value, slider].forEach(view.addSubview)
        self.view = view
        show()
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private var gain: Double { pow(10, slider.doubleValue / 20) }
    private func show() { value.stringValue = "\(Int((gain * 20).rounded()) * 5)%" }

    @MainActor @objc private func slid() {
        show()
        handler(gain, NSApp.currentEvent?.type == .leftMouseUp)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let prefs = Prefs.shared
    private let board = BoardView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
    private lazy var panel = LightPanel(content: board)
    private let edge = EdgeGlow()
    private let chime = Chime()
    private var statusItem: NSStatusItem?
    private var timer: Timer?
    private var sessions: [SessionRecord] = []      // the ones with a light: every session but the hidden ones
    private var allSessions: [SessionRecord] = []   // oldest first
    private var projects: [String] = []             // in the order their lamps stand: first come, first
    private var lastMaintenance = 0.0
    private var iconKey = ""
    private var appNames: [String: String] = [:]
    private let cache = SessionCache()
    private var transcriptSizes: [String: UInt64] = [:]
    private var connection = Connection.State.disconnected
    private var lastConnectionCheck = 0.0
    private var lastUpdateCheck = 0.0

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
            NSApp.terminate(nil)
            return
        }
        Store.ensureDirs()
        Lang.use(prefs.language)
        if Self.runningFromTemporaryLocation {
            askToMoveToApplications()
            return
        }
        Updates.listenIfNoticePending()
        lastUpdateCheck = Date().timeIntervalSince1970 - 3600 + 30   // the first update check half a minute after launch
        board.onClick = { [weak self] record in self?.reveal(record) }
        board.onMenu = { [weak self] event, view, lamp, light in
            guard let self else { return }
            NSMenu.popUpContextMenu(self.makeMenu(for: lamp, light), with: event, for: view)
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item

        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(panelMoved),
                                               name: NSWindow.didMoveNotification, object: panel)
        panel.keepOnTop(prefs.alwaysOnTop)
        refresh()
        restorePosition()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        timer?.tolerance = 0.1
        setUpConnection()
    }

    // MARK: - Connection to Claude Code

    /// Opened straight from the disk image, or from a quarantined download that macOS runs from a temporary
    /// read-only copy: hooks pointing there would break as soon as it closes.
    private static var runningFromTemporaryLocation: Bool {
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") { return true }
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    private func askToMoveToApplications() {
        let alert = NSAlert()
        alert.messageText = L("Please move Watchlamp to your Applications folder first")
        alert.informativeText = L("Drag Watchlamp into the Applications folder and open it from there. Run from the disk image or the Downloads folder, it can't stay connected to Claude Code.")
        alert.addButton(withTitle: L("Quit Watchlamp"))
        bringToFront()
        alert.runModal()
        NSApp.terminate(nil)
    }

    private func setUpConnection() {
        connection = Connection.state()
        switch connection {
        case .connected:
            break
        case .elsewhere:
            try? Connection.connect()   // the app was moved: point the hooks at this copy
            connection = Connection.state()
        case .disconnected, .noClaude:
            if !prefs.askedToConnect { DispatchQueue.main.async { self.offerToConnect() } }
        }
    }

    /// First launch: explain what connecting does, and offer launch at login alongside.
    private func offerToConnect() {
        prefs.askedToConnect = true
        let alert = NSAlert()
        alert.messageText = L("Connect Watchlamp to Claude Code?")
        alert.informativeText = L("Watchlamp adds a few hooks to Claude Code's settings (~/.claude/settings.json) so it can see what each session is doing. The current file is backed up first.")
        alert.addButton(withTitle: L("Connect to Claude Code"))
        alert.addButton(withTitle: L("Not now"))
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L("Launch at login")
        alert.suppressionButton?.state = .on
        bringToFront()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if alert.suppressionButton?.state == .on && SMAppService.mainApp.status != .enabled {
            try? SMAppService.mainApp.register()
        }
        connectNow()
    }

    private func connectNow() {
        do {
            try Connection.connect()
        } catch {
            showSettingsError(error)
        }
        connection = Connection.state()
        refresh()
    }

    private func disconnectNow() {
        do {
            try Connection.disconnect()
        } catch {
            showSettingsError(error)
        }
        connection = Connection.state()
        refresh()
    }

    private func showSettingsError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = L("Couldn't update Claude Code's settings")
        alert.informativeText = (error as? Connection.Failure)?.message ?? error.localizedDescription
        bringToFront()
        alert.runModal()
    }

    private func bringToFront() {
        if #available(macOS 14, *) { NSApp.activate() } else { NSApp.activate(ignoringOtherApps: true) }
    }

    // MARK: - Refresh loop

    private func refresh() {
        let now = Date().timeIntervalSince1970
        var list = cache.loadAll()
        if now - lastMaintenance >= 2 {
            lastMaintenance = now
            list = maintain(list, now: now)
        }
        if now - lastConnectionCheck >= 10 {
            lastConnectionCheck = now
            connection = Connection.state()
        }
        if now - lastUpdateCheck >= 3600 {
            lastUpdateCheck = now
            Updates.checkDaily()
        }
        list.sort { ($0.started, $0.sessionId) < ($1.started, $1.sessionId) }
        allSessions = list
        // A lamp keeps its place while its project has any session.
        var present: [String] = []
        for key in list.map(Project.key) where !present.contains(key) { present.append(key) }
        projects = projects.filter(present.contains) + present.filter { !projects.contains($0) }
        // Hidden sessions are left out of everything below: no light, no sound, no screen glow.
        let hidden = prefs.hidden
        sessions = list.filter { !hidden.contains($0) }
        chime.update(sessions, now: now, prefs: prefs)

        board.update(items(now: now), look: prefs.look)
        fitPanel()
        let overall = aggregate()
        edge.update(state: edgeState(overall), palette: prefs.palette)
        updateIcon(overall)
        if prefs.hideWhenEmpty && list.isEmpty {
            if panel.isVisible { panel.orderOut(nil) }
        } else if !panel.isVisible {
            panel.orderFrontRegardless()
        }
    }

    /// Drops sessions whose Claude Code process has exited, and catches interrupts (which skip the Stop hook).
    private func maintain(_ list: [SessionRecord], now: Double) -> [SessionRecord] {
        var kept: [SessionRecord] = []
        for record in list {
            if let pid = record.pid, pid > 1, !Proc.alive(pid) {
                Store.locked { Store.remove(record.sessionId) }
                continue
            }
            if now - record.updated > 12 * 3600 {
                Store.locked { Store.remove(record.sessionId) }
                continue
            }
            var current = record
            let mainBusy = record.mainActive || record.pending.contains { $0.agent == "main" || $0.agent == "?" }
            // Only re-read a transcript that grew since the last look.
            if mainBusy, let path = record.transcript, let size = Transcript.stat(path)?.size,
               transcriptSizes.updateValue(size, forKey: path) != size,
               Transcript.endsWithInterrupt(path, after: record.updated) {
                Store.locked {
                    // Skip if a newer hook event landed in the meantime.
                    guard var fresh = Store.load(record.sessionId), fresh.updated == record.updated else { return }
                    fresh.endTurn(now, note: "@interrupted")
                    fresh.recompute(now)
                    Store.save(fresh)
                    current = fresh
                }
            }
            // Background work silent for an hour was most likely something that runs until stopped after all.
            if current.waitingOnBackground, current.backgroundAgents == 0, !current.backgroundJobs.isEmpty,
               now - current.updated > SessionRecord.backgroundJobLimit {
                let seen = current.updated
                Store.locked {
                    guard var fresh = Store.load(record.sessionId), fresh.updated == seen else { return }
                    fresh.backgroundJobs = []
                    fresh.recompute(now)
                    Store.save(fresh)
                    current = fresh
                }
            }
            kept.append(current)
        }
        return kept
    }

    private func items(now: Double) -> [LampItem] {
        // Every lamp hidden: one dark lamp stays, so the board can still be right-clicked to bring them back.
        if sessions.isEmpty && !allSessions.isEmpty {
            return [LampItem(id: "hidden", label: "Claude", status: L("All lamps hidden"),
                             detail: L("Right-click to choose which lamps to show"))]
        }
        guard !sessions.isEmpty else {
            return [LampItem(id: "none", label: "Claude", status: L("No sessions"),
                             detail: connection == .connected ? L("Lights up when Claude Code starts working")
                                 : L("Not connected to Claude Code yet. Right-click to connect."))]
        }
        return Project.lamps(allSessions, keys: projects, hidden: prefs.hidden, now: now, yourTurn: prefs.palette.idleLit)
    }

    private func tooltip(_ r: SessionRecord) -> String {
        var lines = [r.cwd]
        if let title = r.title, !title.isEmpty { lines.append(title) }
        if let app = appName(r.hostBundle) { lines.append(L("Running in %@ · click to switch to it", app)) }
        return lines.joined(separator: "\n")
    }

    private func aggregate() -> LightState? {
        if sessions.contains(where: { $0.state == .waiting }) { return .waiting }
        if sessions.contains(where: { $0.state == .working }) { return .working }
        return sessions.isEmpty ? nil : .idle
    }

    private func edgeState(_ overall: LightState?) -> LightState? {
        switch (prefs.edgeMode, overall) {
        case (1, .waiting?), (2, .waiting?): return .waiting
        case (2, .working?): return .working
        default: return nil
        }
    }

    private func updateIcon(_ overall: LightState?) {
        let palette = prefs.palette
        let key = "\(overall?.rawValue ?? "none")|\(palette.id)|\(sessions.count)"
        guard key != iconKey, let button = statusItem?.button else { return }
        iconKey = key
        let lit = overall.map(palette.lit) ?? false
        let color = overall.map(palette.color) ?? .gray
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let dot = NSBezierPath(ovalIn: rect.insetBy(dx: 3.5, dy: 3.5))
            if lit {
                color.setFill()
                dot.fill()
            } else {
                NSColor.black.setStroke()
                dot.lineWidth = 1.6
                dot.stroke()
            }
            return true
        }
        image.isTemplate = !lit
        button.image = image
        let working = sessions.filter { $0.state == .working }.count
        let waiting = sessions.filter { $0.state == .waiting }.count
        button.toolTip = sessions.isEmpty ? L("Watchlamp: no sessions")
            : L("Watchlamp: %ld working, %ld waiting for you, %ld sessions in total", working, waiting, sessions.count)
    }

    private func appName(_ bundle: String?) -> String? {
        guard let bundle else { return nil }
        if let cached = appNames[bundle] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        appNames[bundle] = name
        return name
    }

    // MARK: - Panel placement

    private func fitPanel() {
        let size = board.preferredSize
        let old = panel.frame
        guard abs(old.width - size.width) > 0.5 || abs(old.height - size.height) > 0.5 else { return }
        var origin = old.origin
        if let screen = panel.screen ?? NSScreen.screens.first {
            // Grow away from the nearest screen edges so the board stays where it was parked; it may sit down in
            // the Dock's row (the whole screen's bottom), but not under the menu bar.
            let full = screen.frame, visible = screen.visibleFrame
            if old.midX > full.midX { origin.x = old.maxX - size.width }
            if old.midY > full.midY { origin.y = old.maxY - size.height }
            origin.x = max(full.minX, min(origin.x, full.maxX - size.width))
            origin.y = max(full.minY, min(origin.y, visible.maxY - size.height))
        }
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.invalidateShadow()
    }

    private func restorePosition() {
        if let origin = prefs.origin {
            let frame = NSRect(origin: origin, size: panel.frame.size)
            let core = frame.insetBy(dx: frame.width * 0.3, dy: frame.height * 0.3)
            if NSScreen.screens.contains(where: { $0.frame.intersects(core) }) {
                panel.setFrameOrigin(origin)
                return
            }
        }
        if let screen = NSScreen.screens.first { move(to: screen) }
    }

    private func move(to screen: NSScreen) {
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrameOrigin(NSPoint(x: visible.maxX - size.width - 24, y: visible.maxY - size.height - 24))
        prefs.origin = panel.frame.origin
        if panel.isVisible { panel.orderFrontRegardless() }   // out from behind other windows
    }

    @objc private func panelMoved() {
        prefs.origin = panel.frame.origin
    }

    @objc private func screensChanged() {
        edge.rebuild()
        restorePosition()
        refresh()
    }

    // MARK: - Actions

    private func reveal(_ record: SessionRecord) {
        guard let bundle = record.hostBundle,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            NSSound.beep()
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    private func change(_ edit: (Prefs) -> Void) {
        edit(prefs)
        iconKey = ""
        refresh()
    }

    private func runDemo() {
        guard let executable = Bundle.main.executableURL else { return }
        let process = Process()
        process.executableURL = executable
        process.arguments = ["demo", "12"]
        try? process.run()
    }

    private func setLanguage(_ code: String?) {
        Lang.use(code)
        change { $0.language = code }
    }

    private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = L("Couldn't change the login item")
            alert.informativeText = error.localizedDescription + "\n" + L("You can also add it in System Settings › General › Login Items.")
            bringToFront()
            alert.runModal()
        }
    }

    // MARK: - Menu (menu bar icon and right-click on the board)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        fill(menu)
    }

    /// `lamp`, `light`: the project and the session that were right-clicked, if any; the top of the menu can hide them.
    private func makeMenu(for lamp: LampItem? = nil, _ light: Light? = nil) -> NSMenu {
        let menu = NSMenu()
        fill(menu, lamp: lamp, light: light)
        return menu
    }

    private func fill(_ menu: NSMenu, lamp: LampItem? = nil, light: Light? = nil) {
        menu.autoenablesItems = false
        let now = Date().timeIntervalSince1970
        menu.addItem(ActionItem("Watchlamp", enabled: false))
        if let lamp, !lamp.dark {
            if let light {
                menu.addItem(ActionItem(L("Hide session “%@”", Hook.clip(light.name))) { [weak self] in
                    self?.change { $0.hiddenSessions.append(light.id) }
                })
            }
            menu.addItem(ActionItem(L("Hide project “%@”", Project.name(lamp.id))) { [weak self] in
                self?.change { $0.hiddenProjects.append(lamp.id) }
            })
            menu.addItem(.separator())
        }
        if connection != .connected {
            menu.addItem(ActionItem(L("Connect to Claude Code")) { [weak self] in self?.connectNow() })
        }
        if sessions.isEmpty { menu.addItem(ActionItem(L("No Claude Code sessions"), enabled: false)) }
        for lamp in items(now: now) {
            guard let lead = lamp.lead else { continue }
            func entry(_ name: String, _ light: Light, indent: Int = 0) {
                let entry = ActionItem("\(name)　\(light.status)") { [weak self] in self?.reveal(light.record) }
                entry.image = dot(light.state)
                entry.toolTip = tooltip(light.record)
                entry.indentationLevel = indent
                menu.addItem(entry)
            }
            entry(lamp.label, lead)
            if lamp.lights.count > 1 { lamp.lights.forEach { entry(Hook.clip($0.name), $0, indent: 1) } }
        }
        menu.addItem(.separator())

        menu.addItem(submenu(L("Lamp size"), Prefs.sizes.map { title, value in
            ActionItem(L(title), checked: prefs.size == value) { [weak self] in self?.change { $0.size = value } }
        }))
        menu.addItem(submenu(L("Layout"), [
            ActionItem(L("Horizontal"), checked: !prefs.vertical) { [weak self] in self?.change { $0.vertical = false } },
            ActionItem(L("Vertical"), checked: prefs.vertical) { [weak self] in self?.change { $0.vertical = true } },
            .separator(),
            ActionItem(L("Lamps only"), checked: prefs.lampsOnly) { [weak self] in self?.change { $0.lampsOnly.toggle() } },
        ]))
        menu.addItem(submenu(L("Colors"), Palette.all.map { palette in
            ActionItem(L(palette.title), checked: prefs.paletteID == palette.id) { [weak self] in
                self?.change { $0.paletteID = palette.id }
            }
        }))
        menu.addItem(ActionItem(L("Show what it's doing"), checked: prefs.showDetail, enabled: !prefs.lampsOnly) { [weak self] in
            self?.change { $0.showDetail.toggle() }
        })
        menu.addItem(lampsToShow())
        menu.addItem(.separator())

        menu.addItem(submenu(L("Screen edge glow"), Prefs.edgeModes.enumerated().map { index, title in
            ActionItem(L(title), checked: prefs.edgeMode == index) { [weak self] in self?.change { $0.edgeMode = index } }
        }))
        menu.addItem(submenu(L("Sound"), Prefs.soundModes.enumerated().map { index, title in
            ActionItem(L(title), checked: prefs.soundMode == index) { [weak self] in self?.change { $0.soundMode = index } }
        } + [.separator(), volumeItem(), .separator(),
             submenu(L("Sound when waiting for you"), soundChoices(\.waitingSound)),
             submenu(L("Sound when done"), soundChoices(\.doneSound))]))
        menu.addItem(submenu(L("Move board to"), NSScreen.screens.enumerated().map { index, screen in
            ActionItem(index == 0 ? L("%@ (main)", screen.localizedName) : screen.localizedName) { [weak self] in
                self?.move(to: screen)
            }
        }))
        menu.addItem(ActionItem(L("Always on top"), checked: prefs.alwaysOnTop) { [weak self] in
            guard let self else { return }
            prefs.alwaysOnTop.toggle()
            panel.keepOnTop(prefs.alwaysOnTop)
            if panel.isVisible { panel.orderFrontRegardless() }
        })
        menu.addItem(ActionItem(L("Hide board when there are no sessions"), checked: prefs.hideWhenEmpty) { [weak self] in
            self?.change { $0.hideWhenEmpty.toggle() }
        })
        menu.addItem(.separator())

        menu.addItem(ActionItem(L("Demo the three states (12 s)")) { [weak self] in self?.runDemo() })
        menu.addItem(submenu(L("Language"), [ActionItem(L("Follow system"), checked: prefs.language == nil) { [weak self] in
            self?.setLanguage(nil)
        }] + Lang.choices.map { choice in
            ActionItem(choice.name, checked: prefs.language == choice.code) { [weak self] in self?.setLanguage(choice.code) }
        }))
        if connection == .connected {
            menu.addItem(ActionItem(L("Connected to Claude Code"), checked: true, enabled: false))
            menu.addItem(ActionItem(L("Disconnect from Claude Code")) { [weak self] in self?.disconnectNow() })
        }
        menu.addItem(ActionItem(L("Launch at login"), checked: SMAppService.mainApp.status == .enabled) { [weak self] in
            self?.toggleLogin()
        })
        menu.addItem(.separator())

        menu.addItem(ActionItem(L("Check for Updates…")) { Updates.check() })
        menu.addItem(ActionItem(L("Rate Watchlamp…")) { FormWindow.show(.review) })
        menu.addItem(ActionItem(L("Send a Suggestion…")) { FormWindow.show(.suggestion) })
        menu.addItem(ActionItem(L("Leave a Tip…")) { Website.tip() })
        let maker = ActionItem(L("From the maker of ThermPort…")) { Website.thermport() }
        maker.toolTip = L("ThermPort: a light Mac menu bar monitor for temperature, fans and more")
        menu.addItem(maker)
        menu.addItem(.separator())
        menu.addItem(ActionItem(L("Quit Watchlamp")) { NSApp.terminate(nil) })
    }

    /// One entry per project: those with a session now, and the hidden ones (so they can be shown again even when
    /// nothing runs there). Under a project with several sessions, or a hidden one, each of them. Ticked means shown.
    private func lampsToShow() -> NSMenuItem {
        let hidden = prefs.hidden, sessions = Dictionary(grouping: allSessions, by: Project.key)
        // A worktree hidden by its own folder is listed as a session of its repository while one runs in it.
        let folders = Set(allSessions.map(\.cwd))
        let others = prefs.hiddenProjects.filter { sessions[$0] == nil && !folders.contains($0) }
        let keys = (Array(sessions.keys) + others).sorted {
            Project.name($0).localizedStandardCompare(Project.name($1)) == .orderedAscending
        }
        var entries: [NSMenuItem] = []
        for key in keys {
            let members = sessions[key, default: []], shown = members.filter { !hidden.contains($0) }
            let project = ActionItem(Project.name(key), checked: !shown.isEmpty) { [weak self] in
                self?.change { prefs in
                    if !shown.isEmpty {
                        prefs.hiddenProjects.append(key)
                    } else {
                        prefs.hiddenProjects.removeAll { $0 == key }
                        // Its sessions were all hidden one by one: show them all.
                        let hidden = prefs.hidden
                        if members.allSatisfy(hidden.contains) { Self.show(members, prefs) }
                    }
                }
            }
            project.toolTip = key
            entries.append(project)
            let off = hidden.projects.contains(key)
            guard members.count > 1 || (shown.isEmpty && !off && !members.isEmpty) else { continue }
            for member in members {
                let on = !hidden.contains(member)
                let entry = ActionItem(Hook.clip(Project.sessionName(member, in: members)), checked: on, enabled: !off) { [weak self] in
                    self?.change { prefs in
                        if on { prefs.hiddenSessions.append(member.sessionId) } else { Self.show([member], prefs) }
                    }
                }
                entry.indentationLevel = 1
                entry.toolTip = tooltip(member)
                entries.append(entry)
            }
        }
        if entries.isEmpty { entries.append(ActionItem(L("No Claude Code sessions"), enabled: false)) }
        let any = !hidden.projects.isEmpty || allSessions.contains(where: hidden.contains)
        entries += [.separator(), ActionItem(L("Show all"), enabled: any) { [weak self] in
            self?.change {
                $0.hiddenProjects = []
                $0.hiddenSessions = []
            }
        }]
        return submenu(L("Lamps to show"), entries)
    }

    private static func show(_ members: [SessionRecord], _ prefs: Prefs) {
        prefs.hiddenSessions.removeAll { id in members.contains { $0.sessionId == id } }
        prefs.hiddenProjects.removeAll { folder in members.contains { $0.cwd == folder } }
    }

    /// Picking a sound plays it.
    private func soundChoices(_ setting: ReferenceWritableKeyPath<Prefs, String>) -> [NSMenuItem] {
        Chime.available.map { name in
            ActionItem(name, checked: prefs[keyPath: setting] == name) { [weak self] in
                guard let self else { return }
                prefs[keyPath: setting] = name
                Chime.play(name, volume: prefs.soundVolume)
            }
        }
    }

    /// Letting go of the slider plays the "waiting for you" sound at the new volume.
    private func volumeItem() -> NSMenuItem {
        let item = VolumeItem(L("Volume"), gain: prefs.soundVolume, rtl: Lang.rtl) { [weak self] gain, released in
            guard let self else { return }
            prefs.soundVolume = gain
            if released { Chime.play(prefs.waitingSound, volume: gain) }
        }
        item.toolTip = L("Above 100%, alerts play louder than other apps at the same system volume.")
        return item
    }

    private func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        items.forEach(menu.addItem)
        parent.submenu = menu
        return parent
    }

    private func dot(_ state: LightState) -> NSImage {
        let palette = prefs.palette
        let color = palette.lit(state) ? palette.color(state) : NSColor.tertiaryLabelColor
        return NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1.5, dy: 1.5)).fill()
            return true
        }
    }
}
