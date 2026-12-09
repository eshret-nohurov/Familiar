import AppKit
import ApplicationServices
import Carbon.HIToolbox   // kVK_Escape

/// «Мост» для кликов по системным значкам, пока действует режим экзамена (приём Ice).
///
/// Под ограничением часы, батарея, Wi‑Fi и прочие системные значки видны, но глухи к
/// кликам и к AXPress, а Центр уведомлений не открывается вовсе. Мост ловит клик по
/// такому значку, снимает ограничение на `liftDelay`, повторяет клик и возвращает
/// ограничение, как только появилась панель (сама панель при этом остаётся открытой).
/// Спрятанные значки мелькают на доли секунды. Пункт управления работает и так.
///
/// Event tap живёт на главном run loop, как и в `TabGuard`; нужен Accessibility.
final class SystemItemBridge {
    /// Подготовиться (свежий снимок для стоп-кадра) и продолжить; затем снять ограничение /
    /// вернуть его. Всё это делает MenuBarHider.
    var prepare: ((@escaping () -> Void) -> Void)?
    var lift: (() -> Void)?
    var restore: (() -> Void)?

    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var refreshTimer: Timer?
    /// Рамки «глухих» системных значков в глобальных координатах (начало — левый верх
    /// главного экрана, как у `CGEvent.location` и AX).
    private var deadFrames: [CGRect] = []
    /// Рамки часов и Пункта управления — правая граница «стоп-кадра» (`MenuBarCurtain`).
    private var anchorFrames: [CGRect] = []
    private var isBridging = false
    private var swallowNextMouseUp = false
    private let scanQueue = DispatchQueue(label: "com.eshret.Familiar.menubar-scan")

    /// Ice: при 80–120 мс клики не теряются, при 40–60 мс — теряются. Берём с запасом:
    /// при стоп-кадре ограничение снимается на 30 мс позже (см. MenuBarHider.suspend).
    private static let liftDelay: TimeInterval = 0.15
    /// Повторённые нами клики помечены — их tap пропускает.
    static let replayMarker: Int64 = 0x4641_4D49   // 'FAMI'

    var isRunning: Bool { tap != nil }

    func start() {
        guard tap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1 << CGEventType.leftMouseDown.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseUp.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            Unmanaged<SystemItemBridge>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
        }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .defaultTap, eventsOfInterest: mask, callback: callback,
                                          userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            NSLog("Familiar: не удалось создать event tap для системных значков")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.tap = tap
        runLoopSource = source
        refreshFrames()
        // Основное обновление — по наведению курсора на строку меню (MenuBarHider); это
        // страховка на случай, если раскладка поменялась без участия курсора.
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refreshFrames()
        }
    }

    func stop() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        tap = nil
        runLoopSource = nil
        deadFrames = []
        anchorFrames = []
        isBridging = false
        swallowNextMouseUp = false
    }

    /// Пересчитать рамки (в фоне: AX-запросы к MenuBarAgent). Пока строка меню
    /// перестраивается, часов в дереве может на миг не оказаться — такой скан не берём
    /// (иначе клики по часам перестали бы перехватываться) и повторяем чуть позже.
    func refreshFrames(retries: Int = 3) {
        scanQueue.async { [weak self] in
            let frames = SystemUI.scanItems()
            DispatchQueue.main.async {
                guard let self, self.tap != nil else { return }
                guard !frames.anchors.isEmpty else {
                    guard retries > 0 else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.refreshFrames(retries: retries - 1) }
                    return
                }
                self.deadFrames = frames.dead
                self.anchorFrames = frames.anchors
            }
        }
    }

    /// Левый край часов / Пункта управления на экране (глобальный x) — до него
    /// «стоп-кадр» закрывает строку меню. nil — рамок нет, закрывать всю ширину.
    func coverLimit(for screen: NSScreen) -> CGFloat? {
        // AX считает y от верха главного экрана вниз.
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
        let height = MenuBarCurtain.menuBarHeight(screen)
        let onScreen = anchorFrames.filter {
            $0.midX >= screen.frame.minX && $0.midX <= screen.frame.maxX && $0.midY >= top && $0.midY <= top + height
        }
        return onScreen.map(\.minX).min().map { $0 - 2 }
    }

    // MARK: - Клики

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Self.replayMarker { return pass }
        if type == .leftMouseUp {
            guard swallowNextMouseUp else { return pass }
            swallowNextMouseUp = false
            return nil
        }
        let point = event.location
        guard type == .leftMouseDown, !isBridging,
              deadFrames.contains(where: { $0.contains(point) }) else { return pass }

        swallowNextMouseUp = true
        // Панель уже открыта — клик по значку значит «закрыть»: Escape, без снятия ограничения.
        if SystemUI.isPanelOpen() {
            DispatchQueue.main.async { Self.postEscape() }
            return nil
        }
        isBridging = true
        DispatchQueue.main.async { [weak self] in self?.bridgeClick(at: point) }
        return nil
    }

    private func bridgeClick(at point: CGPoint) {
        guard let prepare else { replayClick(at: point); return }
        prepare { [weak self] in self?.replayClick(at: point) }
    }

    private func replayClick(at point: CGPoint) {
        lift?()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liftDelay) { [weak self] in
            guard let self, self.isBridging else { return }
            let source = CGEventSource(stateID: .hidSystemState)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = CGEvent(mouseEventSource: source, mouseType: type,
                                    mouseCursorPosition: point, mouseButton: .left)
                event?.setIntegerValueField(.eventSourceUserData, value: Self.replayMarker)
                event?.post(tap: .cghidEventTap)
            }
            self.restoreWhenPanelAppears(started: Date())
        }
    }

    /// Вернуть ограничение, как только панель появилась (она останется открытой),
    /// либо через 1.5 с, если так и не появилась.
    private func restoreWhenPanelAppears(started: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self, self.isBridging else { return }
            guard SystemUI.isPanelOpen() || Date().timeIntervalSince(started) > 1.5 else {
                self.restoreWhenPanelAppears(started: started)
                return
            }
            self.isBridging = false
            self.restore?()
            // Значки возвращаются в прежние места после анимации — тогда и пересчитываем.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.refreshFrames() }
        }
    }

    /// Открыть системный значок, которого под ограничением нет вовсе («Сейчас играет»):
    /// снять ограничение (под стоп-кадром), дождаться значка в AX-дереве MenuBarAgent и
    /// нажать его. Не появился — вернуть ограничение и выполнить `fallback`.
    func pressHiddenItem(_ identifier: String, fallback: @escaping () -> Void) {
        guard !isBridging else { return }
        if SystemUI.isPanelOpen() { Self.postEscape(); return }
        isBridging = true
        guard let prepare else { pressAfterLift(identifier, fallback: fallback); return }
        prepare { [weak self] in self?.pressAfterLift(identifier, fallback: fallback) }
    }

    private func pressAfterLift(_ identifier: String, fallback: @escaping () -> Void) {
        lift?()
        let started = Date()
        func attempt() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.isBridging else { return }
                if let item = SystemUI.find(identifier) {
                    AXUIElementPerformAction(item, kAXPressAction as CFString)
                    self.restoreWhenPanelAppears(started: Date())
                } else if Date().timeIntervalSince(started) < 1 {
                    attempt()
                } else {
                    self.isBridging = false
                    self.restore?()
                    fallback()
                }
            }
        }
        attempt()
    }

    private static func postEscape() {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Escape), keyDown: down)?
                .post(tap: .cghidEventTap)
        }
    }
}

/// Системные значки строки меню, которые рисует `MenuBarAgent`, и их панели.
enum SystemUI {
    static let notificationCenterOwner = "com.apple.notificationcenterui"
    static let controlCenterOwner = "com.apple.controlcenter"
    static let nowPlayingItemID = "com.apple.menuextra.now-playing"
    static let controlCenterItemID = "com.apple.menuextra.controlcenter"
    private static let agentBundleID = "com.apple.MenuBarAgent"
    private static let clockItemID = "com.apple.menuextra.clock"

    /// Первый системный значок с таким идентификатором (на экране под курсором — не важно:
    /// поповер откроется у того значка, который нажали).
    static func find(_ identifier: String) -> AXUIElement? {
        guard let agent = NSRunningApplication
            .runningApplications(withBundleIdentifier: agentBundleID).first else { return nil }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return walk(app, depth: 4) { string($0, kAXIdentifierAttribute) == identifier }
    }

    /// Значки приложений в строке меню экрана: pid владельца и рамка (координаты AX).
    /// Рамка — у «ячейки» MenuBarAgent (ей можно верить, в отличие от рамок, которые
    /// сообщает само приложение), владелец — у вложенного элемента: он принадлежит
    /// процессу приложения, а `AXUIElementGetPid` к приложению не обращается.
    static func appItemSlots(on screen: NSScreen) -> [(pid: pid_t, frame: CGRect)] {
        guard let agent = NSRunningApplication
            .runningApplications(withBundleIdentifier: agentBundleID).first else { return [] }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
        let bar = CGRect(x: screen.frame.minX, y: top, width: screen.frame.width,
                         height: MenuBarCurtain.menuBarHeight(screen))
        var result: [(pid_t, CGRect)] = []
        var seen: Set<String> = []
        // У MenuBarAgent на один экран бывает несколько одинаковых окон строки меню (по
        // одному на рабочий стол) — один и тот же значок встречается в каждом.
        for window in children(app) where string(window, kAXRoleAttribute) == kAXWindowRole {
            for slot in children(window) {
                guard let owner = children(slot).first else { continue }
                var pid: pid_t = 0
                guard AXUIElementGetPid(owner, &pid) == .success, pid != agent.processIdentifier else { continue }
                let rect = frame(slot)
                guard !rect.isEmpty, bar.contains(CGPoint(x: rect.midX, y: rect.midY)),
                      seen.insert("\(pid):\(Int(rect.minX.rounded())):\(Int(rect.width.rounded()))").inserted
                else { continue }
                result.append((pid, rect))
            }
        }
        return result
    }

    /// Открыто ли у приложения меню / поповер / панель (окна выше обычного уровня).
    static func hasOpenUI(of pids: Set<pid_t>) -> Bool {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { return false }
            return (window[kCGWindowLayer as String] as? Int ?? 0) > 0
        }
    }

    /// Синтетический клик (помечен — мост его пропускает); курсор потом возвращаем на место.
    static func click(at point: CGPoint) {
        let original = CGEvent(source: nil)?.location
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
            event?.setIntegerValueField(.eventSourceUserData, value: SystemItemBridge.replayMarker)
            event?.post(tap: .cghidEventTap)
        }
        if let original {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { CGWarpMouseCursorPosition(original) }
        }
    }

    /// Рамки системных значков на всех экранах (координаты AX): `dead` — глухие под
    /// ограничением (все `com.apple.menuextra.*`, кроме Пункта управления), `anchors` —
    /// часы и Пункт управления.
    static func scanItems() -> (dead: [CGRect], anchors: [CGRect]) {
        guard let agent = NSRunningApplication
            .runningApplications(withBundleIdentifier: agentBundleID).first else { return ([], []) }
        let app = AXUIElementCreateApplication(agent.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var dead: [CGRect] = [], anchors: [CGRect] = []
        walk(app, depth: 4) { element in
            guard let id = string(element, kAXIdentifierAttribute), id.hasPrefix("com.apple.menuextra.") else { return false }
            let rect = frame(element)
            guard !rect.isEmpty else { return false }
            if id != controlCenterItemID { dead.append(rect) }
            if id == controlCenterItemID || id == clockItemID { anchors.append(rect) }
            return false
        }
        return (dead, anchors)
    }

    /// Открыта ли системная панель: Центр уведомлений (высокое окно — не баннер и не
    /// виджеты рабочего стола, те ниже нулевого уровня), окно Пункта управления / меню
    /// батареи, Wi‑Fi и т. п. или поповер самого MenuBarAgent («Сейчас играет»; окна
    /// строки меню у него ниже 40 pt).
    static func isPanelOpen() -> Bool {
        let owners: [String: Double] = [notificationCenterOwner: 200, controlCenterOwner: 40, agentBundleID: 60]
        var minHeight: [pid_t: Double] = [:]
        for (owner, height) in owners {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: owner) {
                minHeight[app.processIdentifier] = height
            }
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let needed = minHeight[pid],
                  (window[kCGWindowLayer as String] as? Int ?? -1) >= 0 else { return false }
            let height = (window[kCGWindowBounds as String] as? [String: Any])?["Height"] as? Double ?? 0
            return height >= needed
        }
    }

    // MARK: - AX

    /// Обойти дерево AX до глубины `depth`; вернуть первый элемент, для которого `visit` — true.
    /// Элементы собственного процесса пропускаем: AX-запрос к себе с главного потока
    /// ждал бы ответа от этого же, занятого потока до таймаута (6 с).
    @discardableResult
    static func walk(_ element: AXUIElement, depth: Int, _ visit: (AXUIElement) -> Bool) -> AXUIElement? {
        guard depth > 0 else { return nil }
        for child in children(element) {
            var pid: pid_t = 0
            if AXUIElementGetPid(child, &pid) == .success, pid == getpid() { continue }
            if visit(child) { return child }
            if let found = walk(child, depth: depth - 1, visit) { return found }
        }
        return nil
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return value as? String
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
        return value as? [AXUIElement] ?? []
    }

    /// Рамка элемента в координатах AX (начало — левый верхний угол главного экрана).
    private static func frame(_ element: AXUIElement) -> CGRect {
        var position = CGPoint.zero, size = CGSize.zero
        var value: AnyObject?
        if AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &value) == .success,
           let value, CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgPoint, &position)
        }
        if AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
           let value, CFGetTypeID(value) == AXValueGetTypeID() {
            AXValueGetValue(value as! AXValue, .cgSize, &size)
        }
        return CGRect(origin: position, size: size)
    }
}
