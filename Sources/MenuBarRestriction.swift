import Foundation

/// «Режим экзамена» строки меню macOS 27 — закрытый `MenuBarClientCore`.
///
/// С macOS 27 строку меню рисует системный `MenuBarAgent` одним окном, и старый приём
/// Hidden Bar / Ice (растянуть свой значок-разделитель) чужие значки больше не прячет.
/// Единственный доступный без entitlement способ — assertion режима экзамена:
/// показывать только перечисленные приложения и системные значки, остальное убрать.
///
/// Проверено на 27.0.1 (и сходится с Ice PR #995, MenuBarHider):
///   - прячется приложение целиком (по bundle ID), не отдельный значок;
///   - системные значки задаются **номерами** (`MBSystemItemIdentifier`): 0 батарея,
///     1 Bluetooth, 2 часы, 3 мониторы, 4 клавиатура, 5 звук, 6 Wi‑Fi, 7 повтор экрана,
///     8 Пункт управления; разрешаем все 0..<64. Строка превращается в 0 (батарею).
///     «Сейчас играет» и индикаторы камеры/микрофона не разрешить никак;
///   - под ограничением системные значки, кроме Пункта управления, глухи к кликам,
///     а Центр уведомлений не открывается — это обходит `SystemItemBridge`;
///   - со смертью процесса (даже `kill -9`) его ограничения снимаются;
///   - закрытый API может исчезнуть в любом обновлении — тогда `isAvailable == false`.
final class MenuBarRestriction {
    private typealias ActivateFn = @convention(c)
        (AnyObject, Selector, AnyObject, @escaping @convention(block) (AnyObject?) -> Void) -> Void

    private static let allocSel = NSSelectorFromString("alloc")
    private static let configInitSel = NSSelectorFromString("initWithAllowedSystemItems:allowedBundleIdentifiers:")
    private static let activateSel = NSSelectorFromString("activateWithConfiguration:completionHandler:")
    private static let invalidateSel = NSSelectorFromString("invalidate")

    private static let classes: (assertion: NSObject.Type, config: NSObject.Type)? = {
        _ = dlopen("/System/Library/PrivateFrameworks/MenuBarClientCore.framework/MenuBarClientCore", RTLD_NOW)
        guard let assertion = NSClassFromString("MBAssessmentModeAssertion") as? NSObject.Type,
              let config = NSClassFromString("MBAssessmentModeConfiguration") as? NSObject.Type,
              assertion.instancesRespond(to: activateSel),
              assertion.instancesRespond(to: invalidateSel),
              config.instancesRespond(to: configInitSel)
        else { return nil }
        return (assertion, config)
    }()

    static var isAvailable: Bool { classes != nil }

    /// Все системные значки (номера; неизвестные MenuBarAgent пропускает).
    private static let allSystemItems = (0..<64).map { NSNumber(value: $0) } as NSArray

    /// MenuBarAgent отказал во включении — ограничения больше нет.
    var onFailure: (() -> Void)?

    /// Последнее запрошенное ограничение.
    private var current: NSObject?
    /// Все включённые и ещё не снятые, по порядку создания (последнее — `current`).
    private var live: [NSObject] = []

    var isActive: Bool { current != nil }

    /// Показывать только приложения `bundleIDs` (и все системные значки).
    /// Новое включается раньше, чем снимается старое, — иначе значки мигнут.
    /// Возвращает false, если закрытого API нет.
    @discardableResult
    func apply(bundleIDs: [String]) -> Bool {
        guard let classes = Self.classes else { return false }
        // alloc отдаёт +1, который съедает init; init возвращает +1 — его забирает Swift.
        let raw = classes.config.perform(Self.allocSel).takeUnretainedValue()
        guard let config = raw.perform(Self.configInitSel, with: Self.allSystemItems,
                                       with: bundleIDs as NSArray)?.takeRetainedValue()
        else { return false }

        let next = classes.assertion.init()
        current = next
        live.append(next)
        let activate = unsafeBitCast(next.method(for: Self.activateSel), to: ActivateFn.self)
        activate(next, Self.activateSel, config) { [weak self] error in
            DispatchQueue.main.async { self?.activated(next, error: error) }
        }
        // Ответ может и не прийти (MenuBarAgent перезапустился) — прежние всё равно снимаем.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.retire(olderThan: next) }
        return true
    }

    func release() {
        live.forEach { $0.perform(Self.invalidateSel) }
        live = []
        current = nil
    }

    private func activated(_ assertion: NSObject, error: AnyObject?) {
        guard live.contains(where: { $0 === assertion }) else {
            // Сняли, пока включалось, — снимаем ещё раз, уже включённое.
            assertion.perform(Self.invalidateSel)
            return
        }
        if let error {
            NSLog("Familiar: ограничение строки меню не включилось — \(error)")
            if current === assertion {
                release()
                onFailure?()
            } else {
                assertion.perform(Self.invalidateSel)
                live.removeAll { $0 === assertion }
            }
            return
        }
        retire(olderThan: assertion)
    }

    /// Снять всё, что включено раньше `assertion`: оно уже не действует.
    private func retire(olderThan assertion: NSObject) {
        guard let index = live.firstIndex(where: { $0 === assertion }) else { return }
        live[..<index].forEach { $0.perform(Self.invalidateSel) }
        live.removeFirst(index)
    }

    deinit { release() }
}
