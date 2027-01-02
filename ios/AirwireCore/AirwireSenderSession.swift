import Foundation
import AVFoundation
import CoreMedia

/// Coordinates an active Airwire sender pipeline:
/// `AudioFrameAccumulator` -> `AirwireAudioEncoder` -> `AirwirePacketizer` -> `AirwireUDPClient`.
/// Safe to use from both the main app (microphone/USB input) and the ReplayKit Broadcast Extension.
public final class AirwireSenderSession {
    public let sourceName: String
    private let lock = NSLock()
    private let audioLock = NSLock()
    private let micLock = NSLock()

    private var config: AirwireConfig
    private let encoder: AirwireAudioEncoder
    private let packetizer: AirwirePacketizer
    private let udpClient: AirwireUDPClient
    private let accumulator: AudioFrameAccumulator
    private let micAccumulator: AudioFrameAccumulator
    private let micMixBuffer: AirwireMicMixBuffer
    private let darwinNotifier = AirwireDarwinNotifier()
    private var heartbeatTimer: DispatchSourceTimer?

    private var encodedBuffer: [UInt8]
    private var isRunning: Bool = false

    // Stats tracking
    private var packetsSent: UInt64 = 0
    private var bytesSent: UInt64 = 0
    private var sendErrors: UInt64 = 0
    private var encodeErrors: UInt64 = 0
    private var lastError: String?
    private var cachedLevelLeft: Float = 0
    private var cachedLevelRight: Float = 0
    private var cachedInputFormatDescription: String = ""

    private var windowStartTime: TimeInterval = Date().timeIntervalSince1970
    private var windowPackets: UInt64 = 0
    private var windowBytes: UInt64 = 0
    private var lastStatsPublishTime: TimeInterval = 0
    private var lastVerboseLogTime: TimeInterval = 0
    public var onStatsPublished: ((AirwireLiveStats) -> Void)?

    public init(
        config: AirwireConfig,
        sourceName: String,
        onStatsPublished: ((AirwireLiveStats) -> Void)? = nil
    ) throws {
        var sanitized = config
        sanitized.sanitize()
        self.config = sanitized
        self.sourceName = sourceName
        self.onStatsPublished = onStatsPublished
        self.encoder = try AirwireEncoderFactory.makeEncoder(for: sanitized)
        self.packetizer = AirwirePacketizer(initialCapacity: sanitized.pcmPayloadBytes + 64)
        self.udpClient = AirwireUDPClient()
        self.accumulator = AudioFrameAccumulator(
            sampleRate: sanitized.sampleRate,
            channels: sanitized.channels,
            frameSize: sanitized.frameSize
        )
        self.micAccumulator = AudioFrameAccumulator(
            sampleRate: sanitized.sampleRate,
            channels: sanitized.channels,
            frameSize: sanitized.frameSize
        )
        self.micMixBuffer = AirwireMicMixBuffer(capacitySamples: sanitized.sampleRate * sanitized.channels)
        self.encodedBuffer = [UInt8](repeating: 0, count: max(sanitized.pcmPayloadBytes, 4000))

        try self.udpClient.connect(
            host: sanitized.host,
            port: sanitized.port,
            wifiQoSVoicePriority: sanitized.wifiQoSVoicePriority
        )
        self.isRunning = true

        // Only observe cross-process Darwin config notifications when a shared App Group container
        // actually exists; otherwise (TrollStore / SideStore) live updates arrive via localhost UDP
        // IPC and calling AirwireConfig.load() in the extension would overwrite live gain/mute with defaults.
        if AirwireSharedContainer.containerURL != nil {
            darwinNotifier.observe(name: AirwireConstants.configChangedNotification) { [weak self] in
                self?.reloadLiveSettings()
            }
        }

        // Keep shared stats fresh during silence or ReplayKit pauses so the main app
        // does not prematurely unlock fixed settings while the broadcast is still alive.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.publishStats(force: true)
        }
        timer.resume()
        self.heartbeatTimer = timer

        AirwireSharedLogger.shared.log(
            .info,
            "Started \(sourceName) -> \(sanitized.host):\(sanitized.port) (\(sanitized.codec.rawValue), \(sanitized.sampleRate)Hz, \(sanitized.channels)ch, frame=\(sanitized.frameSize), pacing=\(sanitized.packetPacing), repeat=\(sanitized.repeatPackets))"
        )
        publishStats(force: true)
    }

    deinit {
        stop()
    }

    /// Updates live-adjustable settings (volume, mute, log scaling, stereo swap, repeat packets,
    /// mic mixing, verbose logging) without interrupting the audio stream.
    public func updateLiveConfig(_ updated: AirwireConfig) {
        lock.lock()
        self.config.volume = updated.volume
        self.config.logarithmicVolume = updated.logarithmicVolume
        self.config.muted = updated.muted
        self.config.stereoSwap = updated.stereoSwap
        self.config.repeatPackets = min(max(updated.repeatPackets, 1), 5)
        self.config.broadcastMixMic = updated.broadcastMixMic
        self.config.broadcastMicVolume = updated.broadcastMicVolume
        self.config.verboseLogging = updated.verboseLogging
        lock.unlock()
    }

    public func reloadLiveSettings() {
        let latest = AirwireConfig.load()
        updateLiveConfig(latest)
    }

    public func processAppAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        audioLock.lock()
        defer { audioLock.unlock() }

        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        let gain = config.effectiveGainLinear
        let swap = config.stereoSwap
        let mixMic = config.broadcastMixMic
        let micGain = mixMic ? config.broadcastMicVolume : 0
        lock.unlock()

        guard let samples = accumulator.extractInterleavedFloats(from: sampleBuffer) else { return }
        accumulator.pushInterleavedFloats(
            samples,
            gain: gain,
            stereoSwap: swap,
            micMixBuffer: mixMic ? micMixBuffer : nil,
            micMixGain: micGain
        ) { [weak self] frame in
            self?.encodeAndSend(frame: frame)
        }
        syncAccumulatorTelemetry()
        publishStats(force: false)
    }

    public func processMicAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        micLock.lock()
        defer { micLock.unlock() }

        lock.lock()
        let active = isRunning && config.broadcastMixMic
        lock.unlock()
        guard active else { return }
        guard let samples = micAccumulator.extractInterleavedFloats(from: sampleBuffer) else { return }
        micMixBuffer.push(samples)
    }

    public func processMicrophonePCMBuffer(_ pcmBuffer: AVAudioPCMBuffer) {
        audioLock.lock()
        defer { audioLock.unlock() }

        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        let gain = config.effectiveGainLinear
        let swap = config.stereoSwap
        lock.unlock()

        guard let samples = accumulator.extractInterleavedFloats(from: pcmBuffer) else { return }
        accumulator.pushInterleavedFloats(
            samples,
            gain: gain,
            stereoSwap: swap
        ) { [weak self] frame in
            self?.encodeAndSend(frame: frame)
        }
        syncAccumulatorTelemetry()
        publishStats(force: false)
    }

    public func stop() {
        lock.lock()
        guard isRunning else {
            lock.unlock()
            return
        }
        isRunning = false
        let totalPackets = packetsSent
        lock.unlock()

        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        darwinNotifier.removeAll()

        audioLock.lock()
        micLock.lock()
        udpClient.close()
        micMixBuffer.clear()
        accumulator.reset()
        micAccumulator.reset()
        micLock.unlock()
        audioLock.unlock()

        var finalStats = buildStatsSnapshot(isStreaming: false)
        finalStats.levelLeft = 0
        finalStats.levelRight = 0
        finalStats.packetsPerSecond = 0
        finalStats.kbps = 0
        finalStats.save()
        onStatsPublished?(finalStats)

        AirwireSharedLogger.shared.log(.info, "Stopped \(sourceName) (sent \(totalPackets) packets)")
    }

    // MARK: - Internal encode & transmit

    private func encodeAndSend(frame: [Float]) {
        lock.lock()
        let pacing = config.packetPacing
        let repeats = max(1, config.repeatPackets)
        let verbose = config.verboseLogging
        lock.unlock()

        do {
            try encoder.encode(input: frame, output: &encodedBuffer)
        } catch {
            lock.lock()
            encodeErrors += 1
            lastError = error.localizedDescription
            let count = encodeErrors
            lock.unlock()
            if count == 1 || count % 100 == 0 {
                AirwireSharedLogger.shared.log(.error, "Encode error (#\(count)): \(error.localizedDescription)")
            }
            return
        }

        let packet = packetizer.buildPacket(payload: encodedBuffer, packetPacing: pacing)
        let packetLen = UInt64(packet.count)

        for _ in 0..<repeats {
            do {
                _ = try udpClient.send(packet)
                lock.lock()
                packetsSent += 1
                bytesSent += packetLen
                windowPackets += 1
                windowBytes += packetLen
                lock.unlock()
            } catch {
                lock.lock()
                sendErrors += 1
                lastError = error.localizedDescription
                let count = sendErrors
                lock.unlock()
                if count == 1 || count % 200 == 0 {
                    AirwireSharedLogger.shared.log(.warn, "UDP send error (#\(count)): \(error.localizedDescription)")
                }
            }
        }

        if verbose {
            let now = Date().timeIntervalSince1970
            if now - lastVerboseLogTime >= 2.0 {
                lastVerboseLogTime = now
                AirwireSharedLogger.shared.log(
                    .info,
                    "Streaming: \(packetsSent) pkts, \(bytesSent / 1024) KB, errors=\(sendErrors)"
                )
            }
        }
    }

    private func publishStats(force: Bool) {
        let now = Date().timeIntervalSince1970
        if !force && (now - lastStatsPublishTime) < 0.15 {
            return
        }
        lastStatsPublishTime = now
        let snapshot = buildStatsSnapshot(isStreaming: isRunning)
        snapshot.save()
        onStatsPublished?(snapshot)
    }

    private func syncAccumulatorTelemetry() {
        let lvlL = accumulator.levelLeft
        let lvlR = accumulator.levelRight
        let fmt = accumulator.lastInputFormatDescription
        lock.lock()
        cachedLevelLeft = lvlL
        cachedLevelRight = lvlR
        cachedInputFormatDescription = fmt
        lock.unlock()
    }

    private func buildStatsSnapshot(isStreaming: Bool) -> AirwireLiveStats {
        let now = Date().timeIntervalSince1970
        lock.lock()
        let elapsed = max(now - windowStartTime, 0.001)
        let pps = Double(windowPackets) / elapsed
        let kbps = (Double(windowBytes) * 8.0 / 1000.0) / elapsed
        if elapsed >= 1.0 {
            windowStartTime = now
            windowPackets = 0
            windowBytes = 0
        }
        let stats = AirwireLiveStats(
            isStreaming: isStreaming,
            sourceName: sourceName,
            targetAddress: "\(config.host):\(config.port)",
            packetsSent: packetsSent,
            bytesSent: bytesSent,
            sendErrors: sendErrors,
            encodeErrors: encodeErrors,
            packetsPerSecond: pps,
            kbps: kbps,
            levelLeft: cachedLevelLeft,
            levelRight: cachedLevelRight,
            inputFormatDescription: cachedInputFormatDescription,
            lastError: lastError,
            updatedAt: now
        )
        lock.unlock()
        return stats
    }
}
