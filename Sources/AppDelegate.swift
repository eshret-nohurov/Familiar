import Cocoa
import SwiftUI
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var settingsWindow: NSWindow?
    private let state = AppState.shared
    private var cancellables = Set<AnyCancellable>()

    private var statusInfoItem: NSMenuItem!
    private var enabledItem: NSMenuItem!
    private var loginItem: NSMenuItem!

    // MARK: - Жизненный цикл

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupStatusItem()
        state.startMonitoring()

        // Иконка в строке меню отражает реальный статус (вкл + права).
        state.$isActive
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        state.$menuBarSymbol
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateIcon() }
            .store(in: &cancellables)

        // Со скрытием значков левый клик раскрывает их, а меню уходит на правый клик.
        state.$hidesMenuBarIcons
            .receive(on: RunLoop.main)
            .sink { [weak self] hides in
                guard let self else { return }
                self.statusItem.menu = hides ? nil : self.statusMenu
            }
            .store(in: &cancellables)
    }

    /// Повторный запуск (Spotlight, Finder) открывает настройки — путь к ним без значка.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    /// Режим экзамена снимается и сам со смертью процесса, но при обычном выходе — явно.
    func applicationWillTerminate(_ notification: Notification) {
        state.menuBarHider.setEnabled(false)
    }

    // MARK: - Иконка в строке меню

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            // Действие приходит, только пока у значка нет своего меню (скрытие значков включено).
            button.target = self
            button.action = #selector(statusItemClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateIcon()

        let menu = NSMenu()
        menu.delegate = self

        statusInfoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusInfoItem.isEnabled = false
        menu.addItem(statusInfoItem)
        menu.addItem(.separator())

        enabledItem = menu.addItem(withTitle: "Включено", action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        loginItem = menu.addItem(withTitle: "Запускать при входе", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        let switchItem = menu.addItem(withTitle: "Переключить профиль Safari", action: #selector(switchProfile), keyEquivalent: "")
        switchItem.target = self
        menu.addItem(.separator())
        let settings = menu.addItem(withTitle: "Настройки…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        menu.addItem(.separator())
        // target = NSApp: terminate: реализует приложение, а не AppDelegate,
        // иначе пункт становится серым (невалидным).
        let quit = menu.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp

        statusMenu = menu
    }

    @objc private func statusItemClicked() {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        // Раскрывать нечего (или модуль здесь не работает) — левый клик открывает меню.
        if wantsMenu || !state.menuBarHider.isEnabled || !state.menuBarHider.hasPanelApps {
            showMenu()
        } else {
            state.menuBarHider.toggleReveal()
        }
    }

    /// Меню по требованию: временно вешаем его на значок и «нажимаем» значок.
    private func showMenu() {
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        let active = state.isActive
        let symbol = state.menuBarSymbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Familiar")
        image?.isTemplate = true
        button.image = image
        button.alphaValue = active ? 1.0 : 0.45
        button.toolTip = statusText()
    }

    private func statusText() -> String {
        if state.isActive { return "Familiar активен" }
        if state.isEnabled { return "Familiar: нет доступа в «Универсальный доступ»" }
        return "Familiar выключен"
    }

    /// Синхронизируем меню перед открытием.
    func menuWillOpen(_ menu: NSMenu) {
        statusInfoItem.title = statusText()
        enabledItem.state = state.isEnabled ? .on : .off
        loginItem.state = state.launchAtLogin ? .on : .off
    }

    // MARK: - Действия меню

    @objc private func toggleEnabled() { state.isEnabled.toggle() }

    @objc private func toggleLogin() { state.launchAtLogin.toggle() }

    @objc private func switchProfile() { state.switchProfileNow() }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: .zero,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            window.title = "Настройки Familiar"
            window.contentViewController = NSHostingController(rootView: SettingsView())
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}
