import Foundation
import AppKit
import CoreAudio

/// Выводит ли сейчас звук какое-то приложение — сигнал для `NowPlayingStandIn`.
///
/// Без опроса: слушаем уведомления CoreAudio (список устройств и аудио-процессов,
/// «устройство работает») и пересчитываем, только когда что-то поменялось.
/// Страховочный пересчёт — раз в 15 с. (Индикаторы камеры/микрофона не нужны: их
/// системная точка у правого края строки меню видна и под ограничением.)
final class MediaActivity {
    struct State: Equatable {
        /// Звук выводит какое-то приложение (не системные звуки).
        var playback = false
    }

    var onChange: ((State) -> Void)?
    private(set) var state = State()

    private var audioListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var safetyTimer: Timer?
    private var recomputeScheduled = false
    private var isRunning = false

    /// Системные звуки (уведомления, клики) — не «Сейчас играет».
    private static let ignoredPlaybackBundleIDs: Set<String> = [
        "com.apple.notificationcenterui", "com.apple.controlcenter", "com.apple.systemuiserver",
        "com.apple.SystemSoundServer-macOS", "com.apple.coreservices.uiagent",
    ]

    func start() {
        guard !isRunning else { return }
        isRunning = true
        registerListeners()
        recompute()
        safetyTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.recompute() }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        safetyTimer?.invalidate()
        safetyTimer = nil
        removeListeners()
        state = State()
    }

    // MARK: - Уведомления

    private func registerListeners() {
        removeListeners()
        let system = AudioObjectID(kAudioObjectSystemObject)
        // Список устройств поменялся (подключили наушники, камеру) — переподписаться.
        listenAudio(system, kAudioHardwarePropertyDevices, resubscribe: true)
        listenAudio(system, kAudioHardwarePropertyProcessObjectList)
        for device in Self.audioDevices() { listenAudio(device, kAudioDevicePropertyDeviceIsRunningSomewhere) }
    }

    private func listenAudio(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, resubscribe: Bool = false) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.changed(resubscribe: resubscribe) }
        if AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr {
            audioListeners.append((object, address, block))
        }
    }

    private func removeListeners() {
        for (object, address, block) in audioListeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
        }
        audioListeners = []
    }

    /// Уведомления приходят пачками — пересчитываем один раз.
    private func changed(resubscribe: Bool) {
        guard isRunning else { return }
        if resubscribe { registerListeners() }
        guard !recomputeScheduled else { return }
        recomputeScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.recomputeScheduled = false
            self?.recompute()
        }
    }

    private func recompute() {
        guard isRunning else { return }
        let new = State(playback: Self.outputProcesses().contains { pid in
                            guard pid != getpid(),
                                  // Без bundle ID — служебные процессы и утилиты вроде afplay.
                                  let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
                            else { return false }
                            return !Self.ignoredPlaybackBundleIDs.contains(id)
                        })
        guard new != state else { return }
        state = new
        onChange?(new)
    }

    // MARK: - Запросы

    private static func audioDevices() -> [AudioObjectID] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
    }

    /// PID процессов, которые сейчас выводят звук.
    private static func outputProcesses() -> [pid_t] {
        array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList).compactMap { process in
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var running: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(process, &address, 0, nil, &size, &running) == noErr, running != 0
            else { return nil }
            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            return AudioObjectGetPropertyData(process, &pidAddress, 0, nil, &pidSize, &pid) == noErr ? pid : nil
        }
    }

    private static func array(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &result) == noErr else { return [] }
        return result
    }
}
