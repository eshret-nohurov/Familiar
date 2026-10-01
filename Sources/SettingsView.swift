import SwiftUI
import AppKit

struct SettingsView: View {
    @ObservedObject var state = AppState.shared
    @State private var trusted = AppState.shared.guardService.isTrusted

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: state.menuBarSymbol)
                    .font(.system(size: 26))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Familiar").font(.headline)
                    Text("Окно Safari не закроется на последней вкладке")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            Divider()

            Toggle("Включить Familiar", isOn: $state.isEnabled)
            Toggle("Запускать при входе в систему", isOn: $state.launchAtLogin)

            VStack(alignment: .leading, spacing: 6) {
                Text("Значок в строке меню").font(.callout)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(32), spacing: 6), count: 8), spacing: 6) {
                    ForEach(AppState.menuBarSymbols, id: \.self) { symbol in
                        Button { state.menuBarSymbol = symbol } label: {
                            Image(systemName: symbol)
                                .frame(width: 32, height: 26)
                                .background(RoundedRectangle(cornerRadius: 6).fill(
                                    state.menuBarSymbol == symbol ? Color.accentColor.opacity(0.25) : .clear))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(symbol)
                    }
                }
            }

            Divider()

            // Горячая клавиша для переключения профилей Safari по кругу.
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Переключение профиля Safari").font(.callout)
                    Text("Хоткей переключает профили по кругу")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HotKeyRecorder(combo: $state.profileHotKey)
            }

            Divider()

            Toggle("Прятать значки в строке меню", isOn: $state.hidesMenuBarIcons)
                // Выключить можно всегда — даже если модуль здесь не работает.
                .disabled(!MenuBarHider.canHide && !state.hidesMenuBarIcons)
            if !MenuBarHider.isAvailable {
                Text("Не поддерживается этой версией macOS")
                    .font(.caption).foregroundStyle(.secondary)
            } else if !MenuBarHider.isInstalledInApplications {
                Text("Работает, только когда Familiar лежит в папке «Программы» (/Applications)")
                    .font(.caption).foregroundStyle(.secondary)
            } else if state.hidesMenuBarIcons {
                MenuBarHiderSection(hider: state.menuBarHider,
                                    placements: $state.menuBarPlacements,
                                    hotKey: $state.panelHotKey)
            }

            Divider()

            // Статус разрешения Accessibility
            HStack(spacing: 8) {
                Image(systemName: trusted ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(trusted ? .green : .orange)
                Text(trusted ? "Доступ к Универсальному доступу выдан"
                             : "Нужен доступ в «Универсальный доступ»")
                    .font(.callout)
                Spacer()
                if !trusted {
                    Button("Выдать…") {
                        state.guardService.requestAccessibility()
                        refreshTrust()
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 420)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshTrust()
        }
    }

    private func refreshTrust() {
        trusted = state.guardService.isTrusted
    }
}

/// Настройки скрытия значков: место каждого приложения и хоткей, как в Bartender.
private struct MenuBarHiderSection: View {
    @ObservedObject var hider: MenuBarHider
    @Binding var placements: [String: MenuBarHider.Placement]
    @Binding var hotKey: HotKey.Combo?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("«В панели» — появляются по клику на значок Familiar, «Скрыто» — не показываются. Прячется приложение целиком. Пока что-то спрятано, «Сейчас играет» не видно, а вместо системных индикаторов камеры и микрофона Familiar показывает свои точки. Меню Familiar — правым кликом.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if hider.apps.isEmpty {
                Text("Приложений со значками не найдено (для поиска нужен «Универсальный доступ»)")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(hider.apps) { app in row(app) }
                    }
                }
                .frame(height: min(CGFloat(hider.apps.count) * 28, 250))
            }

            Button("Обновить список") { hider.refreshApps() }

            if !MenuBarCurtain.hasPermission {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("Разрешите «Запись экрана» — тогда при клике по часам значки не будут мелькать")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Открыть…") {
                        CGRequestScreenCaptureAccess()
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
                    }
                }
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Показать значки «в панели»").font(.callout)
                    Text("То же, что клик по значку Familiar")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                HotKeyRecorder(combo: $hotKey)
            }
        }
        .onAppear { hider.refreshApps() }
    }

    private func row(_ app: MenuBarHider.App) -> some View {
        HStack(spacing: 8) {
            Image(nsImage: app.icon ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage())
                .resizable()
                .frame(width: 18, height: 18)
            Text(app.name).lineLimit(1)
            if app.staysHidden {
                Text("не из /Applications — будет скрыто")
                    .font(.caption).foregroundStyle(.orange)
                    .help("macOS 27 при скрытии пускает в строку меню только приложения из /Applications")
            } else if !app.isRunning {
                Text("не запущено").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Picker("", selection: placement(for: app.bundleID)) {
                Text("Видно").tag(MenuBarHider.Placement.visible)
                Text("В панели").tag(MenuBarHider.Placement.panel)
                Text("Скрыто").tag(MenuBarHider.Placement.hidden)
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 110)
        }
    }

    /// «Видно» — отсутствие записи: так список не копит приложения, которые ничего не прячут.
    private func placement(for bundleID: String) -> Binding<MenuBarHider.Placement> {
        Binding(
            get: { placements[bundleID] ?? .visible },
            set: { placements[bundleID] = $0 == .visible ? nil : $0 })
    }
}

/// Поле-рекордер горячей клавиши: по нажатию ловит следующую комбинацию.
struct HotKeyRecorder: View {
    @Binding var combo: HotKey.Combo?
    @State private var recording = false
    @State private var monitor: Any?

    var body: some View {
        HStack(spacing: 6) {
            Button(title) { toggle() }
                .frame(minWidth: 110)
            if combo != nil && !recording {
                Button { combo = nil } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Убрать хоткей")
            }
        }
    }

    private var title: String {
        if recording { return "Нажмите клавиши…" }
        return combo?.display ?? "Назначить…"
    }

    private func toggle() { recording ? stop() : start() }

    private func start() {
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            handle(event)
            return nil   // глушим клавишу, пока записываем
        }
    }

    private func stop() {
        recording = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(_ event: NSEvent) {
        if event.keyCode == 53 { stop(); return }   // Escape — отмена записи
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let carbon = HotKey.carbonModifiers(from: flags)
        guard carbon != 0 else { return }   // нужен хотя бы один модификатор
        combo = HotKey.Combo(
            keyCode: UInt32(event.keyCode),
            modifiers: carbon,
            display: glyphs(flags) + keyName(event))
        stop()
    }

    private func glyphs(_ f: NSEvent.ModifierFlags) -> String {
        var s = ""
        if f.contains(.control) { s += "⌃" }
        if f.contains(.option)  { s += "⌥" }
        if f.contains(.shift)   { s += "⇧" }
        if f.contains(.command) { s += "⌘" }
        return s
    }

    private func keyName(_ event: NSEvent) -> String {
        let special: [UInt16: String] = [
            49: "Space", 36: "↩", 48: "⇥", 51: "⌫", 117: "⌦",
            123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        if let s = special[event.keyCode] { return s }
        if let c = event.charactersIgnoringModifiers, !c.isEmpty { return c.uppercased() }
        return "key\(event.keyCode)"
    }
}
