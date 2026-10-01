import AppKit
import ApplicationServices

/// Прячет значки чужих приложений в строке меню — как Bartender, под macOS 27.
///
/// Каждому приложению со значками назначается место (`Placement`): видно, «в панели»
/// (показываются по клику на значок Familiar или хоткею) или скрыто полностью.
/// Прячет `MenuBarRestriction` (режим экзамена), поэтому место задаётся приложению
/// целиком, а не отдельному значку. Системные значки (часы, Пункт управления,
/// батарея…) остаются на месте; клики по ним, глухие под ограничением, проводит
/// `SystemItemBridge`.
///
/// MenuBarAgent пускает только приложения из /Applications (и системные): значки
/// остальных пропадают, даже если разрешены. Поэтому модуль не включается, если сам
/// Familiar лежит не там, — иначе исчезли бы его значок и подменные часы.
///
/// Этап 1: зона «в панели» раскрывается прямо в строке меню; отдельная панель — этап 2.
final class MenuBarHider: ObservableObject {
    enum Placement: String, CaseIterable { case visible, panel, hidden }
    enum Mode { case hidden, revealed }

    struct App: Identifiable {
        let bundleID: String
        let name: String
        let icon: NSImage?
        let isRunning: Bool
        /// Лежит не в /Applications и не в системе — MenuBarAgent спрячет его всегда.
        let staysHidden: Bool
        var id: String { bundleID }
    }

    @Published private(set) var mode: Mode = .hidden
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
    private let privacyIndicators = PrivacyIndicators()
    private let nowPlaying = NowPlayingStandIn()
    private var autoHideTimer: Timer?
    /// Ограничение снято на время клика по системному значку (см. `SystemItemBridge`).
    private var isSuspended = false
    private var appsObservation: NSKeyValueObservation?
    private var updateScheduled = false
    private var agentPID: pid_t?
    /// Что включено сейчас — чтобы не пересоздавать ограничение без изменений.
    private var appliedAllowList: Set<String>?
    private var refreshGeneration = 0
    private let autoHideDelay: TimeInterval = 10
    private static let ownBundleID = Bundle.main.bundleIdentifier ?? "com.eshret.Familiar"
    private static let agentBundleID = "com.apple.MenuBarAgent"
    /// Владельцы системных значков (они разрешены всегда), в список приложений не попадают.
    private static let systemOwners: Set<String> = [
        "com.apple.controlcenter", "com.apple.systemuiserver", agentBundleID,
    ]

    init() {
        bridge.lift = { [weak self] in self?.suspend() }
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
            autoHideTimer?.invalidate()
            isSuspended = false
            mode = .hidden
            restriction.release()
            appliedAllowList = nil
            stopHelpers()
        }
    }

    /// Помощники ограничения: мост для кликов, стоп-кадр, свои индикаторы камеры/микрофона.
    /// Нужны, только пока ограничение действует.
    private func startHelpers() {
        bridge.start()   // повторно — no-op; не стартует без Accessibility, попробуем позже
        curtain.start()
        privacyIndicators.start()
        nowPlaying.start()
    }

    private func stopHelpers() {
        bridge.stop()
        curtain.stop()
        privacyIndicators.stop()
        nowPlaying.stop()
    }

    /// Мосту нужен Accessibility: права могли выдать уже после включения ограничения.
    /// Зовётся таймером AppState; без ограничения или с работающим мостом — no-op.
    func startBridgeIfPossible() {
        guard isEnabled, restriction.isActive, !bridge.isRunning else { return }
        bridge.start()
    }

    /// Клик по значку Familiar или хоткей: показать / спрятать приложения «в панели».
    func toggleReveal() {
        guard isEnabled, !isSuspended else { return }
        mode = mode == .hidden ? .revealed : .hidden
        autoHideTimer?.invalidate()
        if mode == .revealed { scheduleAutoHide(after: autoHideDelay) }
        update()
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
            placement == .hidden || (placement == .panel && mode == .hidden) ? bundleID : nil
        }).intersection(running)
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
        autoHideTimer?.invalidate()
        let covered = curtain.show()
        DispatchQueue.main.asyncAfter(deadline: .now() + (covered ? 0.03 : 0)) { [weak self] in
            guard let self, self.isSuspended else { return }
            self.restriction.release()
            self.appliedAllowList = nil
        }
    }

    private func resume() {
        isSuspended = false
        if mode == .revealed { scheduleAutoHide(after: autoHideDelay) }
        update()
        // Снимаем стоп-кадр, когда MenuBarAgent успеет снова спрятать значки (анимация).
        curtain.hide(after: 0.5)
    }

    // MARK: - Автоскрытие

    private func scheduleAutoHide(after delay: TimeInterval) {
        autoHideTimer?.invalidate()
        autoHideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self, self.mode == .revealed else { return }
            if self.isUsingMenuBar {
                self.scheduleAutoHide(after: 2)
            } else {
                self.mode = .hidden
                self.update()
            }
        }
    }

    /// Пользователь ещё работает со строкой меню: курсор на ней, открыто чьё-то меню
    /// или окно (поповер) приложения из «панели».
    private var isUsingMenuBar: Bool {
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) {
            let barHeight = max(NSStatusBar.system.thickness,
                                screen.frame.maxY - screen.visibleFrame.maxY,
                                screen.safeAreaInsets.top)
            if mouse.y >= screen.frame.maxY - barHeight { return true }
        }
        // Метаданные окон (владелец, уровень) читаются без права «Запись экрана».
        let panelPIDs = Set(placements.filter { $0.value == .panel }.keys.flatMap {
            NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
        })
        let menuLevel = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            let layer = window[kCGWindowLayer as String] as? Int ?? 0
            let pid = window[kCGWindowOwnerPID as String] as? pid_t ?? 0
            return layer == menuLevel || (layer > 0 && panelPIDs.contains(pid))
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
