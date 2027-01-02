import Foundation
import SwiftUI
import Combine
import UIKit

@MainActor
final class StreamViewModel: ObservableObject {
    @Published var config: AirwireConfig {
        didSet {
            if config != oldValue {
                var sanitized = config
                sanitized.sanitize()
                if sanitized != config {
                    config = sanitized
                    return
                }
                config.save(notify: true)
                configLock.lock()
                configSnapshot = config
                configLock.unlock()
                ipcServer.pushLiveConfig(config)
                micEngine.updateLiveConfig(config)
                applyIdleTimer()
            }
        }
    }

    @Published var savedTargets: [AirwireTarget] {
        didSet {
            AirwireTargetStore.save(savedTargets)
        }
    }

    @Published var stats: AirwireLiveStats = AirwireLiveStats()
    @Published var logs: [AirwireLogEntry] = []
    @Published var availableMicInputs: [AudioInputDeviceOption] = []
    @Published var isMicStreaming: Bool = false
    @Published var isScreenCaptured: Bool = UIScreen.main.isCaptured
    @Published var errorMessage: String?

    private let micEngine = MicrophoneCaptureEngine()
    private let ipcServer = AirwireAppIPCServer()
    private let configLock = NSLock()
    private var configSnapshot: AirwireConfig = AirwireConfig()
    private var pollTimer: Timer?
    private var captureObserver: NSObjectProtocol?
    private var foregroundObserver: NSObjectProtocol?
    private var lastIPCStatsAt: TimeInterval = 0

    init() {
        let initialConfig = AirwireConfig.load()
        self.config = initialConfig
        self.configSnapshot = initialConfig
        self.savedTargets = AirwireTargetStore.load()
        self.stats = AirwireLiveStats.load()
        self.logs = AirwireSharedLogger.shared.load()
        self.availableMicInputs = MicrophoneCaptureEngine.availableInputs()
        self.micEngine.onUnexpectedStop = { [weak self] reason in
            Task { @MainActor in
                self?.isMicStreaming = false
                self?.errorMessage = reason
                self?.refreshSharedState()
            }
        }
        applyIdleTimer()
        startIPCServer()
        observeScreenCapture()
        observeForeground()
        startPolling()
        preflightLocalNetworkPermission()
    }

    deinit {
        pollTimer?.invalidate()
        ipcServer.stop()
        if let obs = captureObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = foregroundObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    var isBroadcastActive: Bool {
        stats.isFreshlyActive && stats.sourceName == "System Audio"
    }

    var isAnyStreamActive: Bool {
        isMicStreaming || isBroadcastActive
    }

    func applyPreset(_ preset: AirwirePreset) {
        var updated = config
        updated.apply(preset: preset)
        config = updated
        AirwireSharedLogger.shared.log(.info, "Applied preset: \(preset.title)")
        refreshSharedState()
    }

    func selectTarget(_ target: AirwireTarget) {
        var updated = config
        updated.host = target.host
        updated.port = target.port
        config = updated
    }

    func saveCurrentTarget(name: String) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        let displayName = trimmedName.isEmpty ? trimmedHost : trimmedName
        let newTarget = AirwireTarget(name: displayName, host: trimmedHost, port: config.port)
        if let idx = savedTargets.firstIndex(where: { $0.host == trimmedHost && $0.port == config.port }) {
            savedTargets[idx] = newTarget
        } else {
            savedTargets.append(newTarget)
        }
    }

    func deleteTarget(at offsets: IndexSet) {
        savedTargets.remove(atOffsets: offsets)
    }

    func refreshMicInputs() {
        availableMicInputs = MicrophoneCaptureEngine.availableInputs()
    }

    func toggleMicrophoneStream() {
        if isMicStreaming {
            stopMicrophoneStream()
        } else {
            startMicrophoneStream()
        }
    }

    func startMicrophoneStream() {
        errorMessage = nil
        let trimmedHost = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            errorMessage = "Enter a receiver host or IP address first."
            return
        }
        config.save(notify: true)

        micEngine.requestPermission { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.errorMessage = "Microphone permission denied. Enable it in Settings > Airwire."
                AirwireSharedLogger.shared.log(.error, "Microphone permission denied")
                self.refreshSharedState()
                return
            }
            do {
                try self.micEngine.start(config: self.config)
                self.isMicStreaming = true
                self.refreshMicInputs()
                self.refreshSharedState()
            } catch {
                self.errorMessage = error.localizedDescription
                self.isMicStreaming = false
                AirwireSharedLogger.shared.log(.error, "Mic stream start failed: \(error.localizedDescription)")
                self.refreshSharedState()
            }
        }
    }

    func stopMicrophoneStream() {
        micEngine.stop()
        isMicStreaming = false
        refreshSharedState()
    }

    func requestStopBroadcast() {
        let now = Date().timeIntervalSince1970
        AirwireSharedContainer.writeJSON(now, filename: "stop_request.json")
        let defaults = AirwireConstants.sharedDefaults
        defaults.set(now, forKey: AirwireConstants.stopRequestedAtDefaultsKey)
        AirwireDarwinNotifier.post(name: AirwireConstants.broadcastStopNotification)
        ipcServer.sendStop()
        AirwireSharedLogger.shared.log(.info, "Requested System Audio broadcast stop")
        refreshSharedState()
    }

    private func startIPCServer() {
        ipcServer.configProvider = { [weak self] in
            guard let self = self else { return AirwireConfig.load() }
            self.configLock.lock()
            let snapshot = self.configSnapshot
            self.configLock.unlock()
            return snapshot
        }
        ipcServer.onStats = { [weak self] incoming in
            Task { @MainActor in
                self?.lastIPCStatsAt = Date().timeIntervalSince1970
                self?.stats = incoming
            }
        }
        ipcServer.onLog = { [weak self] entry in
            AirwireSharedLogger.shared.appendRemote(entry)
            Task { @MainActor in
                self?.logs = AirwireSharedLogger.shared.load()
            }
        }
        ipcServer.start()
    }

    private func observeScreenCapture() {
        isScreenCaptured = UIScreen.main.isCaptured
        captureObserver = NotificationCenter.default.addObserver(
            forName: UIScreen.capturedDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isScreenCaptured = UIScreen.main.isCaptured
            }
        }
    }

    /// Rebinds the localhost UDP IPC socket when returning from background suspension
    /// (iOS can reclaim sockets of suspended apps while the user is in another app/game).
    private func observeForeground() {
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.ipcServer.start()
                self?.refreshSharedState()
            }
        }
    }

    /// Triggers iOS's Local Network permission prompt while the main app is in the foreground,
    /// so a ReplayKit broadcast started later from Control Center is not silently blocked by iOS.
    /// Uses mDNS multicast (224.0.0.251:5353) rather than the receiver port so an active
    /// unpaced Airwire receiver is never disturbed by a probe datagram.
    private func preflightLocalNetworkPermission() {
        DispatchQueue.global(qos: .utility).async {
            for host in ["224.0.0.251", "ff02::fb"] {
                let probe = AirwireUDPClient()
                if (try? probe.connect(host: host, port: 5353, wifiQoSVoicePriority: false)) != nil {
                    _ = try? probe.send([0x00])
                    probe.close()
                }
            }
        }
    }

    func clearLogs() {
        AirwireSharedLogger.shared.clear()
        logs = []
    }

    func formattedLogsText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return logs.map { entry in
            let ts = formatter.string(from: Date(timeIntervalSince1970: entry.timestamp))
            return "[\(ts)] [\(entry.level.rawValue.uppercased())] \(entry.message)"
        }.joined(separator: "\n")
    }

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshSharedState()
            }
        }
    }

    func refreshSharedState() {
        // Don't overwrite fresher stats received directly over localhost UDP IPC
        let now = Date().timeIntervalSince1970
        if now - lastIPCStatsAt >= 2.0 {
            let latestStats = AirwireLiveStats.load()
            if latestStats != stats {
                stats = latestStats
            }
        }
        let latestLogs = AirwireSharedLogger.shared.load()
        if latestLogs.count != logs.count || latestLogs.last?.id != logs.last?.id {
            logs = latestLogs
        }
    }

    private func applyIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = config.keepScreenAwake
    }
}
