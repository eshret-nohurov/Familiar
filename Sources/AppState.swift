import AppKit
import ServiceManagement

/// Состояние приложения + сохранение настроек. Единый источник правды для меню и окна настроек.
final class AppState: ObservableObject {
    static let shared = AppState()

    private let defaults = UserDefaults.standard
    let guardService = TabGuard()
    let menuBarHider = MenuBarHider()
    private let profileSwitcher = ProfileSwitcher()
    private lazy var profileHotKeyHandler = HotKey { [weak self] in self?.profileSwitcher.cycleToNext() }
    private lazy var panelHotKeyHandler = HotKey { [weak self] in self?.menuBarHider.toggleReveal() }
    private var timer: Timer?

    /// Включён ли перехват ⌘W (желание пользователя).
    @Published var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.isEnabled)
            refresh()
        }
    }

    /// Запускать ли Familiar при входе в систему.
    @Published var launchAtLogin: Bool {
        didSet { applyLaunchAtLogin() }
    }

    /// Реально работает: включён И права Accessibility выданы И tap поднят.
    @Published private(set) var isActive = false

    /// Глобальная комбинация для циклического переключения профилей Safari (nil — не задана).
    @Published var profileHotKey: HotKey.Combo? {
        didSet {
            // Одна комбинация — одно действие: иначе вторая регистрация молча не пройдёт.
            if profileHotKey?.sameKeys(as: panelHotKey) == true { panelHotKey = nil }
            save(profileHotKey, prefix: Keys.profileHotKey)
            applyHotKeys()
        }
    }

    /// Прятать значки чужих приложений в строке меню (модуль `MenuBarHider`).
    @Published var hidesMenuBarIcons: Bool {
        didSet {
            defaults.set(hidesMenuBarIcons, forKey: Keys.hidesMenuBarIcons)
            menuBarHider.setEnabled(hidesMenuBarIcons)
            // Список приложений и нажатие настоящих часов / Пункта управления идут через AX.
            if hidesMenuBarIcons && !guardService.isTrusted { guardService.requestAccessibility() }
            // «Запись экрана» — для стоп-кадра строки меню (без неё значки мелькают при клике по часам).
            if hidesMenuBarIcons && !MenuBarCurtain.hasPermission { CGRequestScreenCaptureAccess() }
            applyHotKeys()
        }
    }

    /// Места приложений в строке меню по bundle ID («в панели» / «скрыто»; «видно» не хранится).
    @Published var menuBarPlacements: [String: MenuBarHider.Placement] {
        didSet {
            defaults.set(menuBarPlacements.mapValues(\.rawValue), forKey: Keys.menuBarPlacements)
            menuBarHider.placements = menuBarPlacements
        }
    }

    /// Символ SF Symbols для значка Familiar в строке меню.
    @Published var menuBarSymbol: String {
        didSet { defaults.set(menuBarSymbol, forKey: Keys.menuBarSymbol) }
    }

    /// Варианты значка Familiar в настройках.
    static let menuBarSymbols = [
        "wand.and.stars", "sparkles", "star", "moon.stars", "cat", "pawprint", "hare", "bolt",
        "leaf", "flame", "eye", "circle.grid.2x2", "square.grid.2x2", "ellipsis.circle",
        "chevron.left.2", "line.3.horizontal.decrease",
    ]

    /// Комбинация, показывающая спрятанные значки (как клик по значку Familiar).
    @Published var panelHotKey: HotKey.Combo? {
        didSet {
            if panelHotKey?.sameKeys(as: profileHotKey) == true { profileHotKey = nil }
            save(panelHotKey, prefix: Keys.panelHotKey)
            applyHotKeys()
        }
    }

    private enum Keys {
        static let isEnabled = "isEnabled"
        static let hidesMenuBarIcons = "hidesMenuBarIcons"
        static let menuBarPlacements = "menuBarPlacements"
        static let menuBarSymbol = "menuBarSymbol"
        // Префиксы комбинаций: к ним добавляются Code / Mods / Display.
        static let profileHotKey = "profileHotKey"
        static let panelHotKey = "panelHotKey"
    }

    private init() {
        isEnabled = defaults.object(forKey: Keys.isEnabled) as? Bool ?? true
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
        let symbol = defaults.string(forKey: Keys.menuBarSymbol) ?? ""
        menuBarSymbol = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil
            ? symbol : AppState.menuBarSymbols[0]
        hidesMenuBarIcons = defaults.bool(forKey: Keys.hidesMenuBarIcons)
        let storedPlacements = defaults.dictionary(forKey: Keys.menuBarPlacements) as? [String: String] ?? [:]
        menuBarPlacements = storedPlacements.compactMapValues(MenuBarHider.Placement.init(rawValue:))
        profileHotKey = loadCombo(prefix: Keys.profileHotKey)
        panelHotKey = loadCombo(prefix: Keys.panelHotKey)
    }

    /// Запустить наблюдение: один раз спросить права и далее поддерживать tap в нужном состоянии.
    func startMonitoring() {
        if (isEnabled || hidesMenuBarIcons) && !guardService.isTrusted {
            guardService.requestAccessibility()   // системный промпт (показывается один раз)
        }
        if hidesMenuBarIcons && !MenuBarCurtain.hasPermission {
            CGRequestScreenCaptureAccess()   // для стоп-кадра строки меню (см. MenuBarCurtain)
        }
        refresh()
        // didSet не срабатывает при инициализации — применяем сохранённое явно.
        menuBarHider.placements = menuBarPlacements
        if hidesMenuBarIcons { menuBarHider.setEnabled(true) }
        applyHotKeys()
        // Подхватываем выдачу/отзыв прав без перезапуска приложения.
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    /// Переключить профиль Safari немедленно (пункт меню / для отладки).
    func switchProfileNow() { profileSwitcher.cycleToNext() }

    /// Хоткей панели занимает комбинацию, только пока скрытие значков включено.
    private func applyHotKeys() {
        register(profileHotKey, in: profileHotKeyHandler)
        register(hidesMenuBarIcons ? panelHotKey : nil, in: panelHotKeyHandler)
    }

    private func register(_ combo: HotKey.Combo?, in hotKey: HotKey) {
        if let combo { hotKey.register(combo) } else { hotKey.unregister() }
    }

    private func loadCombo(prefix: String) -> HotKey.Combo? {
        guard let code = defaults.object(forKey: prefix + "Code") as? Int else { return nil }
        return HotKey.Combo(
            keyCode: UInt32(code),
            modifiers: UInt32(defaults.integer(forKey: prefix + "Mods")),
            display: defaults.string(forKey: prefix + "Display") ?? "")
    }

    private func save(_ combo: HotKey.Combo?, prefix: String) {
        guard let combo else {
            for suffix in ["Code", "Mods", "Display"] { defaults.removeObject(forKey: prefix + suffix) }
            return
        }
        defaults.set(Int(combo.keyCode), forKey: prefix + "Code")
        defaults.set(Int(combo.modifiers), forKey: prefix + "Mods")
        defaults.set(combo.display, forKey: prefix + "Display")
    }

    private func refresh() {
        guardService.sync(enabled: isEnabled)
        let active = isEnabled && guardService.isRunning
        if active != isActive { isActive = active }
        menuBarHider.startBridgeIfPossible()
    }

    private func applyLaunchAtLogin() {
        do {
            if launchAtLogin {
                if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
            } else {
                if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            }
        } catch {
            NSLog("Familiar: ошибка автозапуска — \(error.localizedDescription)")
            DispatchQueue.main.async { [weak self] in
                self?.launchAtLogin = (SMAppService.mainApp.status == .enabled)
            }
        }
    }
}
