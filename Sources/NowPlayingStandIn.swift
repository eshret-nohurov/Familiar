import AppKit

/// Замена значка «Сейчас играет», пока действует режим экзамена.
///
/// Под ограничением macOS 27 прячет «Сейчас играет» и разрешить его нельзя, а узнать,
/// есть ли что-то в «Сейчас играет», стороннему приложению нечем: `MediaRemote` для них
/// закрыт (отдаёт пусто). Поэтому сигнал — звук (`MediaActivity.playback`): значок виден,
/// пока какое-то приложение выводит звук, и ещё `linger` после паузы (как системный,
/// который тоже держится какое-то время). Клик открывает настоящий «Сейчас играет».
final class NowPlayingStandIn {
    var onClick: (() -> Void)?

    private var item: NSStatusItem?
    private var lingerTimer: Timer?
    private static let linger: TimeInterval = 5 * 60

    func update(playback: Bool) {
        if playback {
            lingerTimer?.invalidate()
            lingerTimer = nil
            if item == nil { createItem() }
        } else if item != nil, lingerTimer == nil {
            lingerTimer = Timer.scheduledTimer(withTimeInterval: Self.linger, repeats: false) { [weak self] _ in
                self?.lingerTimer = nil
                self?.removeItem()
            }
        }
    }

    func stop() {
        lingerTimer?.invalidate()
        lingerTimer = nil
        removeItem()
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
}
