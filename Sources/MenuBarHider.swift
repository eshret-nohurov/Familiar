import AppKit
import ApplicationServices

/// Прячет значки чужих приложений в строке меню — как Bartender, под macOS 27.
///
/// Каждому приложению со значками назначается место (`Placement`): видно, «в панели»
/// (`MenuBarPanel` по клику на значок Familiar или хоткею — как Bartender Bar) или
/// скрыто полностью.
/// Прячет `MenuBarRestriction` (режим экзамена), поэтому место задаётся приложению
/// целиком, а не отдельному значку. Системные значки (часы, Пункт управления,
/// батарея…) остаются на месте; клики по ним, глухие под ограничением, проводит
/// `SystemItemBridge`.
///
/// MenuBarAgent пускает только приложения из /Applications (и системные): значки
/// остальных пропадают, даже если разрешены. Поэтому модуль не включается, если сам
/// Familiar лежит не там, — иначе исчезли бы его значок и подменные часы.
///
/// Значки «в панели» спрятаны всегда; в строку меню приложение пускается только на
/// время (`temporarilyAllowed`): снять картинки его значков для панели или открыть
/// его меню по клику в панели. И то и другое — под стоп-кадром (`MenuBarCurtain`).
final class MenuBarHider: ObservableObject {
    enum Placement: String, CaseIterable { case visible, panel, hidden }

    struct App: Identifiable {
        let bundleID: String
        let name: String
        let icon: NSImage?
        let isRunning: Bool
        /// Лежит не в /Applications и не в системе — MenuBarAgent спрячет его всегда.
        let staysHidden: Bool
        var id: String { bundleID }
    }

    /// Приложения со значками в строке меню (+ настроенные, но не найденные) — для настроек.
    @Published private(set) var apps: [App] = []

    /// Места приложений по bundle ID; `.visible` не хранится. Задаёт AppState.
    var placements: [String: Placement] = [:] { didSet { update() } }

    var hasPanelApps: Bool { placements.values.contains(.panel) }

    static var isAvailable: Bool { MenuBarRestriction.isAvailable }
    /// Familiar лежит в /Applications (не в DerivedData, не на образе, не в App Translocation).
    static var isInstalledInApplications: Bool { isTrustedLocation(Bundle.main.bundleURL) }
    static var canHide: Bool { isAvailable && isInstalledInApplications }

    private(set) var isEnabled = false
    private let restriction = MenuBarRestriction()
    private let bridge = SystemItemBridge()
    private let curtain = MenuBarCurtain()
    private let nowPlaying = NowPlayingStandIn()
    private let mediaActivity = MediaActivity()
    private var hoverTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var mouseInMenuBar = false
    private var lastHoverRefresh = Date.distantPast
    private let panel = MenuBarPanel()
    /// Приложения, которым на время разрешено показаться в строке меню.
    private var temporarilyAllowed: Set<String> = []
    /// Настоящие картинки значков «в панели» (слева направо) и когда сняты.
    private var itemImages: [String: (images: [NSImage], takenAt: Date)] = [:]
    private var isCapturingImages = false
    private var menuWatchTimer: Timer?
    private static let imageMaxAge: TimeInterval = 15 * 60
    /// Ограничение снято на время клика по системному значку (см. `SystemItemBridge`).
    private var isSuspended = false
    private var appsObservation: NSKeyValueObservation?
    private var updateScheduled = false
    private var agentPID: pid_t?
    /// Что включено сейчас — чтобы не пересоздавать ограничение без изменений.
    private var appliedAllowList: Set<String>?
    private var refreshGeneration = 0
    private static let ownBundleID = Bundle.main.bundleIdentifier ?? "com.eshret.Familiar"
    private static let agentBundleID = "com.apple.MenuBarAgent"
    /// Владельцы системных значков (они разрешены всегда), в список приложений не попадают.
    private static let systemOwners: Set<String> = [
        "com.apple.controlcenter", "com.apple.systemuiserver", agentBundleID,
    ]

    init() {
        bridge.prepare = { [weak self] then in
            guard let self else { return then() }
            self.curtain.ensureFresh(then)
        }
        bridge.lift = { [weak self] in self?.suspend() }
        mediaActivity.onChange = { [weak self] state in self?.applyMediaState(state) }
        bridge.restore = { [weak self] in self?.resume() }
        curtain.coverLimit = { [weak bridge] screen in bridge?.coverLimit(for: screen) }
        nowPlaying.onClick = { [weak self] in
            // Нет «Сейчас играет» — откроем Пункт управления: там тоже есть управление
            // воспроизведением, и он открывается и под ограничением.
            self?.bridge.pressHiddenItem(SystemUI.nowPlayingItemID) {
                if let cc = SystemUI.find(SystemUI.controlCenterItemID) {
                    AXUIElementPerformAction(cc, kAXPressAction as CFString)
                }
            }
        }
        panel.onSelect = { [weak self] item in self?.openFromPanel(item) }
        restriction.onFailure = { [weak self] in
            self?.appliedAllowList = nil
            self?.stopHelpers()
        }
    }

    // MARK: - Управление

    func setEnabled(_ enabled: Bool) {
        let enabled = enabled && Self.canHide
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        if enabled {
            // Ограничение — белый список: каждое новое приложение надо в него добавить.
            // didLaunchApplicationNotification для LSUIElement-приложений не приходит,
            // а почти все приложения строки меню такие — следим за самим списком.
            agentPID = Self.agentProcessID()
            appsObservation = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
                DispatchQueue.main.async { self?.scheduleUpdate() }
            }
            update()
        } else {
            appsObservation = nil
            menuWatchTimer?.invalidate()
            panel.close()
            isSuspended = false
            temporarilyAllowed = []
            restriction.release()
            appliedAllowList = nil
            stopHelpers()
        }
    }

    /// Помощники ограничения: мост для кликов, стоп-кадр, замена «Сейчас играет».
    /// Нужны, только пока ограничение действует.
    private func startHelpers() {
        bridge.start()   // повторно — no-op; не стартует без Accessibility, попробуем позже
        curtain.start()
        if hoverTimer == nil {
            mediaActivity.start()
            applyMediaState(mediaActivity.state)
            // Курсор пришёл в строку меню — скорее всего, сейчас будет клик: заранее
            // снимаем стоп-кадр и обновляем рамки системных значков. Положение курсора
            // проверяем 4 раза в секунду: глобальный монитор `.mouseMoved` дороже — система
            // доставляла бы каждое движение мыши (~1–2% процессора, пока мышь двигается).
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.checkHover() }
            timer.tolerance = 0.1
            RunLoop.main.add(timer, forMode: .common)
            hoverTimer = timer
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { [weak self] _ in self?.bridge.refreshFrames() }
        }
    }

    private func stopHelpers() {
        bridge.stop()
        curtain.stop()
        mediaActivity.stop()
        nowPlaying.stop()
        hoverTimer?.invalidate()
        hoverTimer = nil
        screenObserver.map(NotificationCenter.default.removeObserver)
        screenObserver = nil
    }

    private func applyMediaState(_ state: MediaActivity.State) {
        nowPlaying.update(playback: state.playback)
    }

    private func checkHover() {
        let mouse = NSEvent.mouseLocation
        let inBar = NSScreen.screens.contains { screen in
            NSMouseInRect(mouse, screen.frame, false)
                && mouse.y >= screen.frame.maxY - MenuBarCurtain.menuBarHeight(screen)
        }
        let entered = inBar && !mouseInMenuBar
        mouseInMenuBar = inBar
        // Пришёл в строку меню — или задержался в ней (курсор часто остаётся там после
        // клика по часам): готовим стоп-кадр и рамки, но не чаще раза в 2 с.
        guard inBar, !isSuspended, entered || Date().timeIntervalSince(lastHoverRefresh) > 2 else { return }
        lastHoverRefresh = Date()
        curtain.prefetch()
        bridge.refreshFrames()
    }

    /// Мосту нужен Accessibility: права могли выдать уже после включения ограничения.
    /// Зовётся таймером AppState; без ограничения или с работающим мостом — no-op.
    func startBridgeIfPossible() {
        guard isEnabled, restriction.isActive, !bridge.isRunning else { return }
        bridge.start()
    }

    /// Клик по значку Familiar или хоткей: открыть / закрыть панель.
    func toggleReveal() {
        guard isEnabled, !isSuspended else { return }
        if panel.isShown { panel.close(); return }
        let (point, screen) = panelAnchor()
        panel.show(panelItems(), near: point, on: screen)
        refreshPanelImages(on: screen)
    }

    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            // MenuBarAgent перезапустился — его ограничения умерли вместе с ним: ставим заново.
            let agent = Self.agentProcessID()
            if agent != self.agentPID {
                self.agentPID = agent
                self.restriction.release()
                self.appliedAllowList = nil
            }
            self.update()
        }
    }

    /// Привести ограничение в соответствие с настройками, режимом и запущенными приложениями.
    private func update() {
        guard isEnabled, !isSuspended else { return }
        let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        // Прячем только запущенные: иначе режим экзамена зря унёс бы часы.
        let hidden = Set(placements.compactMap { bundleID, placement in
            placement == .visible ? nil : bundleID
        }).subtracting(temporarilyAllowed).intersection(running)
        guard !hidden.isEmpty else {
            restriction.release()
            appliedAllowList = nil
            stopHelpers()
            return
        }
        startHelpers()
        let allowed = running.subtracting(hidden).union([Self.ownBundleID])
        guard allowed != appliedAllowList || !restriction.isActive else { return }
        if restriction.apply(bundleIDs: Array(allowed)) {
            appliedAllowList = allowed
            // Раскладка строки меню поменялась — пересчитать рамки системных значков.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.bridge.refreshFrames() }
        } else {
            appliedAllowList = nil
            stopHelpers()
        }
    }

    // MARK: - Клик по системному значку

    /// Мост снимает ограничение на время клика: KVO и прочие `update()` не должны
    /// вернуть его раньше времени. Сначала кладём стоп-кадр и снимаем ограничение чуть
    /// позже — чтобы стоп-кадр попал на экран раньше, чем вернутся значки.
    private func suspend() {
        isSuspended = true
        let covered = curtain.show()
        DispatchQueue.main.asyncAfter(deadline: .now() + (covered ? 0.03 : 0)) { [weak self] in
            guard let self, self.isSuspended else { return }
            self.restriction.release()
            self.appliedAllowList = nil
        }
    }

    private func resume() {
        isSuspended = false
        update()
        // Снимаем стоп-кадр, когда MenuBarAgent успеет снова спрятать значки (анимация).
        curtain.hide(after: 0.5)
    }

    // MARK: - Панель

    /// Где показать панель: у курсора, если он в строке меню (клик по значку Familiar),
    /// иначе (хоткей) — справа, у системных значков экрана с курсором.
    private func panelAnchor() -> (NSPoint, NSScreen) {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.screens[0]
        let inBar = mouse.y >= screen.frame.maxY - MenuBarCurtain.menuBarHeight(screen)
        let x = inBar ? mouse.x : (bridge.coverLimit(for: screen) ?? screen.frame.maxX - 200)
        return (NSPoint(x: x, y: screen.frame.maxY), screen)
    }

    private func panelItems() -> [MenuBarPanel.Item] {
        let running = NSWorkspace.shared.runningApplications
        let items = placements.filter { $0.value == .panel }.keys.flatMap { id -> [MenuBarPanel.Item] in
            guard let app = running.first(where: { $0.bundleIdentifier == id }) else { return [] }
            let name = app.localizedName ?? id
            let available = Self.isTrustedLocation(app.bundleURL)
            if let images = itemImages[id]?.images, !images.isEmpty {
                return images.enumerated().map {
                    MenuBarPanel.Item(bundleID: id, index: $0.offset, image: $0.element, isSnapshot: true,
                                      name: name, available: available)
                }
            }
            let icon = app.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
            return [MenuBarPanel.Item(bundleID: id, index: 0, image: icon, isSnapshot: false,
                                      name: name, available: available)]
        }
        return items.sorted {
            let order = $0.name.localizedCaseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.index < $1.index : order == .orderedAscending
        }
    }

    /// Снять настоящие картинки значков «в панели»: на долю секунды пустить эти приложения
    /// в строку меню (под стоп-кадром — внешне ничего не дёрнется), найти их значки в
    /// AX-дереве MenuBarAgent и вырезать из снимка строки меню, сделанного мимо стоп-кадра.
    private func refreshPanelImages(on screen: NSScreen) {
        guard #available(macOS 14.0, *), MenuBarCurtain.hasPermission, !isCapturingImages, !isSuspended else { return }
        let running = NSWorkspace.shared.runningApplications
        let stale = placements.filter { $0.value == .panel }.keys.filter { id in
            guard let app = running.first(where: { $0.bundleIdentifier == id }),
                  Self.isTrustedLocation(app.bundleURL) else { return false }
            return Date().timeIntervalSince(itemImages[id]?.takenAt ?? .distantPast) > Self.imageMaxAge
        }
        guard !stale.isEmpty else { return }
        isCapturingImages = true
        curtain.ensureFresh { [weak self] in
            guard let self, self.isEnabled, !self.isSuspended, self.curtain.show() else {
                self?.isCapturingImages = false
                return
            }
            self.temporarilyAllowed.formUnion(stale)
            self.update()
            // MenuBarAgent расставит значки (с анимацией) — тогда снимаем.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                Task { @MainActor in
                    let owners = Dictionary(running.compactMap { app in
                        app.bundleIdentifier.flatMap { stale.contains($0) ? (app.processIdentifier, $0) : nil }
                    }, uniquingKeysWith: { first, _ in first })
                    let slots = SystemUI.appItemSlots(on: screen).filter { owners[$0.pid] != nil }
                    let shot = await self.curtain.captureBar(on: screen)
                    self.temporarilyAllowed.subtract(stale)
                    self.update()
                    self.curtain.hide(after: 0.5)
                    self.isCapturingImages = false
                    guard let shot else { return }
                    for id in stale {
                        let images = slots.filter { owners[$0.pid] == id }.map(\.frame)
                            .sorted { $0.minX < $1.minX }
                            .compactMap { Self.crop(shot, to: $0, on: screen) }
                        if !images.isEmpty { self.itemImages[id] = (images, Date()) }
                    }
                    self.panel.update(self.panelItems())
                }
            }
        }
    }

    /// Вырезать значок (рамка в координатах AX) из снимка строки меню экрана.
    private static func crop(_ shot: (image: CGImage, frame: NSRect), to slot: CGRect, on screen: NSScreen) -> NSImage? {
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY   // AX: y вниз от главного экрана
        let scale = CGFloat(shot.image.width) / shot.frame.width
        let rect = CGRect(x: (slot.minX - screen.frame.minX) * scale, y: (slot.minY - top) * scale,
                          width: slot.width * scale, height: slot.height * scale).integral
        return shot.image.cropping(to: rect).map { NSImage(cgImage: $0, size: slot.size) }
    }

    /// Клик по значку в панели: на время пустить приложение в строку меню (под
    /// стоп-кадром), нажать его значок — меню откроется на своём месте — и спрятать
    /// значок снова, когда меню закроется.
    private func openFromPanel(_ item: MenuBarPanel.Item) {
        guard isEnabled, !isSuspended, item.available else { return }
        let pids = Set(NSRunningApplication.runningApplications(withBundleIdentifier: item.bundleID)
            .map(\.processIdentifier))
        guard !pids.isEmpty else { return }
        let (_, screen) = panelAnchor()
        curtain.ensureFresh { [weak self] in
            guard let self, self.isEnabled, !self.isSuspended else { return }
            self.curtain.show()
            self.temporarilyAllowed.insert(item.bundleID)
            self.update()
            self.clickWhenVisible(item, pids: pids, on: screen, started: Date())
        }
    }

    private func clickWhenVisible(_ item: MenuBarPanel.Item, pids: Set<pid_t>, on screen: NSScreen, started: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            let slots = SystemUI.appItemSlots(on: screen).filter { pids.contains($0.pid) }.map(\.frame)
                .sorted { $0.minX < $1.minX }
            if slots.count > item.index {
                // Значок появляется с анимацией — даём доехать до места, иначе клик мимо.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let settled = SystemUI.appItemSlots(on: screen).filter { pids.contains($0.pid) }.map(\.frame)
                        .sorted { $0.minX < $1.minX }
                    let target = settled.count > item.index ? settled[item.index] : slots[item.index]
                    SystemUI.click(at: CGPoint(x: target.midX, y: target.midY))
                    self.watchMenu(of: item.bundleID, pids: pids)
                }
            } else if Date().timeIntervalSince(started) < 1.5 {
                self.clickWhenVisible(item, pids: pids, on: screen, started: started)
            } else {
                // Значок так и не появился — вернуть как было.
                self.temporarilyAllowed.remove(item.bundleID)
                self.update()
                self.curtain.hide(after: 0.3)
            }
        }
    }

    /// Пока меню (поповер) приложения открыто, его значок виден в строке меню — как и
    /// положено. Закрылось (или так и не открылось за 3 с) — прячем снова.
    private func watchMenu(of bundleID: String, pids: Set<pid_t>) {
        curtain.hide(after: 0.4)
        let started = Date()
        var sawOpen = false
        menuWatchTimer?.invalidate()
        menuWatchTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let open = SystemUI.hasOpenUI(of: pids)
            if open { sawOpen = true }
            let elapsed = Date().timeIntervalSince(started)
            guard (!open && (sawOpen || elapsed > 3)) || elapsed > 300 else { return }
            timer.invalidate()
            self.temporarilyAllowed.remove(bundleID)
            self.update()
        }
    }

    // MARK: - Список приложений

    /// Обновить список приложений со значками в строке меню (для окна настроек).
    /// Значки ищем через Accessibility (`AXExtrasMenuBar`), поэтому в фоне и с таймаутом.
    func refreshApps() {
        let candidates = NSWorkspace.shared.runningApplications.compactMap { app -> (pid_t, App)? in
            guard app.activationPolicy != .prohibited, let id = app.bundleIdentifier,
                  id != Self.ownBundleID, !Self.systemOwners.contains(id) else { return nil }
            return (app.processIdentifier,
                    App(bundleID: id, name: app.localizedName ?? id, icon: app.icon, isRunning: true,
                        staysHidden: !Self.isTrustedLocation(app.bundleURL)))
        }
        let configured = Array(placements.keys)
        refreshGeneration += 1
        let generation = refreshGeneration
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var found: [String: App] = [:]
            for (pid, app) in candidates where found[app.bundleID] == nil && Self.hasStatusItems(pid) {
                found[app.bundleID] = app
            }
            // Настроенные, но сейчас без значков (не запущены или уже спрятаны).
            for id in configured where found[id] == nil { found[id] = Self.appInfo(id) }
            let sorted = found.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async {
                guard let self, self.refreshGeneration == generation else { return }   // устаревший проход
                self.apps = sorted
            }
        }
    }

    private static func hasStatusItems(_ pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)   // зависшее приложение не должно держать список
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(app, "AXExtrasMenuBar" as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let bar = value as! AXUIElement
        AXUIElementSetMessagingTimeout(bar, 0.25)
        var count: CFIndex = 0
        return AXUIElementGetAttributeValueCount(bar, kAXChildrenAttribute as CFString, &count) == .success
            && count > 0
    }

    private static func appInfo(_ bundleID: String) -> App {
        let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return App(bundleID: bundleID, name: bundleID, icon: nil, isRunning: running, staysHidden: false)
        }
        var name = FileManager.default.displayName(atPath: url.path)
        if name.hasSuffix(".app") { name = String(name.dropLast(4)) }
        return App(bundleID: bundleID, name: name, icon: NSWorkspace.shared.icon(forFile: url.path),
                   isRunning: running, staysHidden: !isTrustedLocation(url))
    }

    /// Там, откуда MenuBarAgent пускает значки в режиме экзамена (проверено: /Applications
    /// и системные приложения; из других папок значки пропадают).
    private static func isTrustedLocation(_ url: URL?) -> Bool {
        guard let path = url?.resolvingSymlinksInPath().path else { return false }
        return path.hasPrefix("/Applications/") || path.hasPrefix("/System/")
    }

    private static func agentProcessID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: agentBundleID).first?.processIdentifier
    }
}
