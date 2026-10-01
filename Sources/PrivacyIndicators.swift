import AppKit
import CoreAudio
import CoreMediaIO

/// Индикаторы камеры и микрофона, пока действует режим экзамена.
///
/// Под ограничением macOS 27 прячет свои индикаторы (зелёная / оранжевая точка) вместе
/// со всем, что не разрешено, — разрешить их нельзя. Familiar показывает замену: свой
/// значок с точками, пока камера или микрофон заняты. Читаем только «занято ли
/// устройство», к самим данным доступа не нужно.
final class PrivacyIndicators {
    private var item: NSStatusItem?
    private var timer: Timer?
    private var shown: (camera: Bool, microphone: Bool) = (false, false)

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
        let camera = Self.isCameraInUse()
        let microphone = Self.isMicrophoneInUse()
        guard camera || microphone else { removeItem(); return }
        guard item == nil || shown != (camera, microphone) else { return }
        if item == nil {
            // Ставим рядом с Пунктом управления, как системные индикаторы. Позицию macOS 27
            // учитывает, только если записать её перед созданием (см. CLAUDE.md).
            let cc = UserDefaults(suiteName: "com.apple.controlcenter")
            let base = cc?.object(forKey: "NSStatusItem Preferred Position BentoBox") as? Double ?? 190
            UserDefaults.standard.set(base + 30, forKey: "NSStatusItem Preferred Position FamiliarPrivacy")
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.autosaveName = "FamiliarPrivacy"
            self.item = item
        }
        shown = (camera, microphone)
        item?.button?.image = Self.dots(camera: camera, microphone: microphone)
        item?.button?.toolTip = [camera ? "Используется камера" : nil, microphone ? "Используется микрофон" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func removeItem() {
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
        shown = (false, false)
    }

    private static func dots(camera: Bool, microphone: Bool) -> NSImage {
        let colors = [camera ? NSColor.systemGreen : nil, microphone ? NSColor.systemOrange : nil].compactMap { $0 }
        let diameter: CGFloat = 8, gap: CGFloat = 4
        let width = CGFloat(colors.count) * diameter + CGFloat(colors.count - 1) * gap
        return NSImage(size: NSSize(width: width, height: 16), flipped: false) { rect in
            for (index, color) in colors.enumerated() {
                color.setFill()
                NSBezierPath(ovalIn: NSRect(x: CGFloat(index) * (diameter + gap), y: (rect.height - diameter) / 2,
                                            width: diameter, height: diameter)).fill()
            }
            return true
        }
    }

    // MARK: - Устройства

    /// Работает ли хоть одна камера (CoreMediaIO, «запущено где-нибудь»).
    private static func isCameraInUse() -> Bool {
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var devices = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &devices) == noErr else { return false }
        var running = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        return devices.contains { device in
            var value: UInt32 = 0
            var got: UInt32 = 0
            return CMIOObjectGetPropertyData(device, &running, 0, nil, UInt32(MemoryLayout<UInt32>.size), &got, &value) == noErr
                && value != 0
        }
    }

    /// Пишет ли кто-нибудь звук с микрофона: по процессам CoreAudio (`IsRunningInput`),
    /// а не по устройствам — у гарнитуры «устройство работает» и при одном воспроизведении.
    private static func isMicrophoneInUse() -> Bool {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return false }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &processes) == noErr else { return false }
        var input = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        return processes.contains { process in
            var value: UInt32 = 0
            var valueSize = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(process, &input, 0, nil, &valueSize, &value) == noErr && value != 0
        }
    }
}
