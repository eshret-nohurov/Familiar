import AppKit
import ScreenCaptureKit

/// «Стоп-кадр» строки меню на время, пока `SystemItemBridge` снимает ограничение.
///
/// Чтобы открылся Центр уведомлений, ограничение приходится на доли секунды снимать,
/// и спрятанные значки на это время возвращаются. Поверх строки меню кладём её
/// недавний снимок — значки под ним появляются и пропадают незаметно. Часы и Пункт
/// управления снимок не закрывает: они живые. Спрятанные значки macOS 27 может
/// поставить и между системными, поэтому закрываем всё левее часов / Пункта управления.
///
/// Окно — на уровне `.popUpMenu`: на 25 (`.statusBar`) строка меню macOS 27 рисуется
/// поверх, на 101 — нет, в том числе пока значки перестраиваются. Снимки —
/// ScreenCaptureKit, нужно право «Запись экрана»; без него занавеса нет, значки мелькают.
///
/// Снимаем не по таймеру (это ~1% процессора постоянно), а по требованию: заранее —
/// когда курсор пришёл в строку меню (`prefetch`), и в крайнем случае — прямо перед
/// снятием ограничения (`ensureFresh`, +~0.2 с к открытию панели).
final class MenuBarCurtain {
    private struct Snapshot {
        let image: CGImage
        let frame: NSRect          // кусок строки меню в координатах Cocoa
        let takenAt: Date
        let frontApp: pid_t?       // сменилось приложение — сменились и его меню
    }

    /// Правая граница закрываемой области на экране (левее часов / Пункта управления).
    var coverLimit: ((NSScreen) -> CGFloat?)?

    static var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    private var snapshots: [CGDirectDisplayID: Snapshot] = [:]
    private var panels: [NSPanel] = []
    private var hideWorkItem: DispatchWorkItem?
    private var isRunning = false
    private var isCapturing = false
    private var captureWaiters: [() -> Void] = []
    /// Снимок старше — уже не годится для стоп-кадра (на нём устаревшие меню/значки).
    private static let maxAge: TimeInterval = 5

    var isShown: Bool { !panels.isEmpty }

    func start() { isRunning = true }

    func stop() {
        isRunning = false
        hideWorkItem?.cancel()
        removePanels()
        snapshots = [:]
    }

    /// Снять заранее, если снимок устарел (курсор пришёл в строку меню).
    func prefetch() {
        guard !isFresh else { return }
        refresh()
    }

    /// Убедиться, что есть свежий снимок, и продолжить (сразу или после снимка).
    func ensureFresh(_ then: @escaping () -> Void) {
        guard isRunning, Self.hasPermission, !isFresh else { then(); return }
        captureWaiters.append(then)
        refresh()
    }

    private var isFresh: Bool {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return !snapshots.isEmpty && snapshots.values.allSatisfy {
            Date().timeIntervalSince($0.takenAt) < Self.maxAge - 1 && $0.frontApp == front
        }
    }

    /// Положить стоп-кадр поверх строки меню на каждом экране, где есть свежий снимок.
    /// Возвращает false, если закрыть нечем (нет права или снимок устарел).
    @discardableResult
    func show() -> Bool {
        hideWorkItem?.cancel()
        guard panels.isEmpty else { return true }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        for screen in NSScreen.screens {
            guard let id = screen.displayID, let shot = snapshots[id],
                  Date().timeIntervalSince(shot.takenAt) < Self.maxAge, shot.frontApp == front
            else { continue }
            panels.append(Self.makePanel(shot))
        }
        if panels.isEmpty {
            NSLog("Familiar: стоп-кадра нет (право «Запись экрана»: \(Self.hasPermission ? "есть" : "нет"), снимков: \(snapshots.count))")
        }
        return !panels.isEmpty
    }

    /// Убрать стоп-кадр через `delay` — когда строка меню успеет снова спрятать значки.
    func hide(after delay: TimeInterval) {
        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.removePanels() }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func removePanels() {
        panels.forEach { $0.orderOut(nil) }
        panels = []
    }

    // MARK: - Снимки

    private func refresh() {
        // Пока висит стоп-кадр, снимать нечего: в кадр попал бы он сам.
        guard isRunning, panels.isEmpty, !isCapturing, Self.hasPermission else { finishWaiters(); return }
        let regions = NSScreen.screens.compactMap { screen -> (CGDirectDisplayID, NSRect, CGFloat)? in
            guard let id = screen.displayID else { return nil }
            let height = Self.menuBarHeight(screen)
            let right = min(coverLimit?(screen) ?? screen.frame.maxX, screen.frame.maxX)
            let frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - height,
                               width: right - screen.frame.minX, height: height)
            return frame.width > 0 ? (id, frame, screen.backingScaleFactor) : nil
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard #available(macOS 14.0, *) else { finishWaiters(); return }   // SCScreenshotManager — с 14
        isCapturing = true
        Task { @MainActor [weak self] in
            let result = await Self.capture(regions, front: front)
            guard let self else { return }
            self.isCapturing = false
            if self.isRunning { self.snapshots = result }   // остановили, пока снимали
            self.finishWaiters()
        }
    }

    private func finishWaiters() {
        let waiters = captureWaiters
        captureWaiters = []
        waiters.forEach { $0() }
    }

    /// Снимок всей строки меню экрана мимо собственного стоп-кадра — для картинок значков.
    @available(macOS 14.0, *)
    @MainActor
    func captureBar(on screen: NSScreen) async -> (image: CGImage, frame: NSRect)? {
        guard Self.hasPermission, let id = screen.displayID else { return nil }
        let own = Set(panels.map { CGWindowID($0.windowNumber) })
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
              let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        let height = Self.menuBarHeight(screen)
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(x: 0, y: 0, width: screen.frame.width, height: height)
        config.width = Int(screen.frame.width * screen.backingScaleFactor)
        config.height = Int(height * screen.backingScaleFactor)
        config.showsCursor = false
        let filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { own.contains($0.windowID) })
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        else { return nil }
        return (image, NSRect(x: screen.frame.minX, y: screen.frame.maxY - height, width: screen.frame.width, height: height))
    }

    @available(macOS 14.0, *)
    private static func capture(_ regions: [(CGDirectDisplayID, NSRect, CGFloat)],
                                front: pid_t?) async -> [CGDirectDisplayID: Snapshot] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        else { return [:] }
        var result: [CGDirectDisplayID: Snapshot] = [:]
        for (id, frame, scale) in regions {
            guard let display = content.displays.first(where: { $0.displayID == id }) else { continue }
            let config = SCStreamConfiguration()
            // sourceRect — в точках дисплея, начало в его левом верхнем углу.
            config.sourceRect = CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
            config.width = Int(frame.width * scale)
            config.height = Int(frame.height * scale)
            config.showsCursor = false
            let filter = SCContentFilter(display: display, excludingWindows: [])
            if let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) {
                result[id] = Snapshot(image: image, frame: frame, takenAt: Date(), frontApp: front)
            }
        }
        return result
    }

    private static func makePanel(_ shot: Snapshot) -> NSPanel {
        let panel = NSPanel(contentRect: shot.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .popUpMenu
        // По умолчанию NSPanel прячется, когда активным становится другое приложение, —
        // а Центр уведомлений как раз забирает фокус в момент открытия.
        panel.hidesOnDeactivate = false
        panel.canHide = false
        panel.ignoresMouseEvents = true   // повторённый мостом клик должен пройти к значку
        panel.hasShadow = false
        panel.isOpaque = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        let view = NSImageView(frame: NSRect(origin: .zero, size: shot.frame.size))
        view.image = NSImage(cgImage: shot.image, size: shot.frame.size)
        view.imageScaling = .scaleAxesIndependently
        panel.contentView = view
        panel.orderFrontRegardless()
        panel.display()
        return panel
    }

    static func menuBarHeight(_ screen: NSScreen) -> CGFloat {
        max(NSStatusBar.system.thickness, screen.frame.maxY - screen.visibleFrame.maxY, screen.safeAreaInsets.top)
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}
