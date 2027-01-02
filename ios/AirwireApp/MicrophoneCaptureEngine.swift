import Foundation
import AVFoundation

public struct AudioInputDeviceOption: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let portType: String
}

/// Captures microphone or external USB-C / Lightning audio interface input directly
/// inside the main app using `AVAudioEngine`. Works in both TrollStore and LiveContainer.
final class MicrophoneCaptureEngine {
    private var engine: AVAudioEngine?
    private var senderSession: AirwireSenderSession?
    private var activeConfig: AirwireConfig?
    private var isRunning: Bool = false
    private var configChangeObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    var onUnexpectedStop: ((String) -> Void)?

    deinit {
        removeObservers()
    }

    static func availableInputs() -> [AudioInputDeviceOption] {
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord && session.category != .record {
            try? session.setCategory(
                .playAndRecord,
                mode: .measurement,
                options: [.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
            )
        }
        return (session.availableInputs ?? []).map { port in
            AudioInputDeviceOption(
                id: port.uid,
                name: port.portName,
                portType: port.portType.rawValue
            )
        }
    }

    func requestPermission(completion: @escaping (Bool) -> Void) {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            completion(true)
        case .denied:
            completion(false)
        case .undetermined:
            session.requestRecordPermission { granted in
                DispatchQueue.main.async {
                    completion(granted)
                }
            }
        @unknown default:
            completion(false)
        }
    }

    func start(config: AirwireConfig) throws {
        stop()

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(
            .playAndRecord,
            mode: .measurement,
            options: [.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try? audioSession.setPreferredSampleRate(Double(config.sampleRate))
        let ioDuration = Double(config.frameSize) / Double(max(config.sampleRate, 8000))
        try? audioSession.setPreferredIOBufferDuration(max(0.002, min(ioDuration, 0.06)))

        if let preferredUID = config.preferredMicInputUID,
           let port = audioSession.availableInputs?.first(where: { $0.uid == preferredUID }) {
            try? audioSession.setPreferredInput(port)
        }

        try audioSession.setActive(true)

        let session = try AirwireSenderSession(config: config, sourceName: "Mic / External Input")
        self.senderSession = session
        self.activeConfig = config

        do {
            try startAudioEngine(session: session, config: config)
        } catch {
            session.stop()
            self.senderSession = nil
            self.activeConfig = nil
            throw error
        }

        self.isRunning = true
        installObservers()
    }

    func updateLiveConfig(_ config: AirwireConfig) {
        activeConfig = config
        senderSession?.updateLiveConfig(config)
    }

    func stop() {
        removeObservers()
        if let engine = engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        senderSession?.stop()
        senderSession = nil
        activeConfig = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var active: Bool { isRunning }

    // MARK: - Engine lifecycle & route-change recovery

    private func startAudioEngine(session: AirwireSenderSession, config: AirwireConfig) throws {
        if let existing = engine {
            existing.inputNode.removeTap(onBus: 0)
            existing.stop()
        }

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(
                domain: "AirwireMic",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "No active audio input format available."]
            )
        }

        let tapBufferSize = AVAudioFrameCount(max(config.frameSize, 256))
        inputNode.installTap(onBus: 0, bufferSize: tapBufferSize, format: inputFormat) { buffer, _ in
            session.processMicrophonePCMBuffer(buffer)
        }

        newEngine.prepare()
        try newEngine.start()
        self.engine = newEngine
    }

    private func installObservers() {
        removeObservers()
        let nc = NotificationCenter.default

        configChangeObserver = nc.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleEngineConfigChange()
        }

        interruptionObserver = nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            self?.handleInterruption(notification)
        }
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        if let obs = configChangeObserver {
            nc.removeObserver(obs)
            configChangeObserver = nil
        }
        if let obs = interruptionObserver {
            nc.removeObserver(obs)
            interruptionObserver = nil
        }
    }

    private func handleEngineConfigChange() {
        guard isRunning, let session = senderSession, let config = activeConfig else { return }
        AirwireSharedLogger.shared.log(.info, "Audio route changed; restarting capture engine...")
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startAudioEngine(session: session, config: config)
        } catch {
            let reason = "Mic stream stopped after route change: \(error.localizedDescription)"
            AirwireSharedLogger.shared.log(.error, reason)
            stop()
            onUnexpectedStop?(reason)
        }
    }

    private func handleInterruption(_ notification: Notification) {
        guard isRunning,
              let info = notification.userInfo,
              let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeVal) else {
            return
        }
        if type == .ended, let session = senderSession, let config = activeConfig {
            do {
                try AVAudioSession.sharedInstance().setActive(true)
                try startAudioEngine(session: session, config: config)
                AirwireSharedLogger.shared.log(.info, "Resumed mic capture after audio interruption")
            } catch {
                let reason = "Mic stream failed to resume after interruption: \(error.localizedDescription)"
                AirwireSharedLogger.shared.log(.error, reason)
                stop()
                onUnexpectedStop?(reason)
            }
        }
    }
}
