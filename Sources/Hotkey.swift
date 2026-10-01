import AppKit
import Carbon.HIToolbox

/// Глобальный горячий ключ через Carbon `RegisterEventHotKey`.
///
/// Системный и не требует Accessibility — права нужны только действию, которое он
/// запускает. Один экземпляр — одна комбинация; экземпляров может быть несколько.
final class HotKey {
    /// Комбинация: виртуальный keyCode (как у kVK_*) + Carbon-модификаторы (cmdKey | …).
    struct Combo: Equatable {
        var keyCode: UInt32
        var modifiers: UInt32
        var display: String     // например «⌥⌘P» — для отображения в настройках

        /// Та же клавиша с теми же модификаторами (подпись `display` не сравниваем).
        func sameKeys(as other: Combo?) -> Bool {
            keyCode == other?.keyCode && modifiers == other?.modifiers
        }
    }

    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void
    private let id: EventHotKeyID

    /// У каждого экземпляра свой id: по нему обработчик узнаёт «свои» нажатия.
    private static var nextID: UInt32 = 1

    init(action: @escaping () -> Void) {
        self.action = action
        id = EventHotKeyID(signature: 0x50454B31 /* 'PEK1' */, id: HotKey.nextID)
        HotKey.nextID += 1
    }

    var isRegistered: Bool { ref != nil }

    /// Регистрирует комбинацию. Возвращает false, если ключ уже занят другим приложением.
    @discardableResult
    func register(_ combo: Combo) -> Bool {
        unregister()
        installHandler()
        let status = RegisterEventHotKey(
            combo.keyCode, combo.modifiers, id,
            GetApplicationEventTarget(), 0, &ref)
        guard status == noErr else {
            NSLog("Familiar: не удалось зарегистрировать хоткей (OSStatus \(status))")
            ref = nil
            return false
        }
        return true
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref); self.ref = nil }
    }

    /// Carbon-обработчик ставим один раз и держим до конца жизни объекта.
    /// Обработчики всех экземпляров висят на одной цели и вызываются цепочкой:
    /// чужое нажатие возвращаем с `eventNotHandledErr`, чтобы оно дошло до владельца.
    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                let me = Unmanaged<HotKey>.fromOpaque(userData!).takeUnretainedValue()
                var pressed = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed)
                guard status == noErr,
                      pressed.signature == me.id.signature, pressed.id == me.id.id
                else { return OSStatus(eventNotHandledErr) }
                me.action()
                return noErr
            },
            1, &spec,
            Unmanaged.passUnretained(self).toOpaque(),
            &handler)
    }

    deinit {
        unregister()
        if let handler { RemoveEventHandler(handler) }
    }

    /// Перевод модификаторов AppKit → Carbon (для `RegisterEventHotKey`).
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var c: UInt32 = 0
        if flags.contains(.command) { c |= UInt32(cmdKey) }
        if flags.contains(.option)  { c |= UInt32(optionKey) }
        if flags.contains(.control) { c |= UInt32(controlKey) }
        if flags.contains(.shift)   { c |= UInt32(shiftKey) }
        return c
    }
}
