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
    private var isRunning: Bool = false

    static func availableInputs() -> [AudioInputDeviceOption] {
        let session = AVAudioSession.sharedInstance()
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
        let engine = AVAudioEngine()
        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)

        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            session.stop()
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

        engine.prepare()
        try engine.start()

        self.engine = engine
        self.senderSession = session
        self.isRunning = true
    }

    func updateLiveConfig(_ config: AirwireConfig) {
        senderSession?.updateLiveConfig(config)
    }

    func stop() {
        if let engine = engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        senderSession?.stop()
        senderSession = nil
        isRunning = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    var active: Bool { isRunning }
}
