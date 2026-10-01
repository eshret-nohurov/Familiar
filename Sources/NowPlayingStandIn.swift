import AppKit
import CoreAudio

/// Замена значка «Сейчас играет», пока действует режим экзамена.
///
/// Под ограничением macOS 27 прячет «Сейчас играет» и разрешить его нельзя, а узнать,
/// есть ли что-то в «Сейчас играет», стороннему приложению нечем: `MediaRemote` для них
/// закрыт (отдаёт пусто). Поэтому сигнал — CoreAudio: значок виден, пока какое-то
/// приложение выводит звук, и ещё `linger` после паузы (как системный, который тоже
/// держится какое-то время). Клик открывает настоящий «Сейчас играет» через мост.
final class NowPlayingStandIn {
    var onClick: (() -> Void)?

    private var item: NSStatusItem?
    private var timer: Timer?
    private var lastPlayback: Date?
    private static let linger: TimeInterval = 5 * 60
    /// Системные звуки (уведомления, клики) — не «Сейчас играет».
    private static let ignoredBundleIDs: Set<String> = [
        "com.apple.notificationcenterui", "com.apple.controlcenter", "com.apple.systemuiserver",
        "com.apple.SystemSoundServer-macOS", "com.apple.coreservices.uiagent",
    ]

    func start() {
        guard timer == nil else { return }
        update()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        removeItem()
    }

    private func update() {
        if Self.isSomethingPlaying() { lastPlayback = Date() }
        let visible = lastPlayback.map { Date().timeIntervalSince($0) < Self.linger } ?? false
        if visible, item == nil { createItem() }
        if !visible { removeItem() }
    }

    private func createItem() {
        // Позицию macOS 27 учитывает, только если записать её перед созданием (см. CLAUDE.md).
        let cc = UserDefaults(suiteName: "com.apple.controlcenter")
        let position = cc?.object(forKey: "NSStatusItem Preferred Position NowPlaying") as? Double
            ?? (cc?.object(forKey: "NSStatusItem Preferred Position BentoBox") as? Double ?? 190) + 60
        UserDefaults.standard.set(position, forKey: "NSStatusItem Preferred Position FamiliarNowPlaying")
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.autosaveName = "FamiliarNowPlaying"
        let image = NSImage(systemSymbolName: "play.circle", accessibilityDescription: "Сейчас играет")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "Сейчас играет"
        item.button?.target = self
        item.button?.action = #selector(clicked)
        self.item = item
    }

    private func removeItem() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }

    @objc private func clicked() {
        // Обработчик снимает ограничение и перестраивает строку меню — после клика.
        DispatchQueue.main.async { [weak self] in self?.onClick?() }
    }

    /// Выводит ли звук хоть одно приложение, кроме системных (процессы CoreAudio).
    private static func isSomethingPlaying() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        return processes.contains { process in
            var output = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var runningSize = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &output, 0, nil, &runningSize, &running) == noErr,
                  running != 0 else { return false }
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid)
            guard pid != getpid() else { return false }
            // Без bundle ID — служебные процессы и утилиты вроде afplay, не медиаплееры.
            guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
            return !ignoredBundleIDs.contains(bundleID)
        }
    }
}
