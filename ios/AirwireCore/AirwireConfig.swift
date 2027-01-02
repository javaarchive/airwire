import Foundation

public enum AirwireConstants {
    public static let extensionSuffix = ".BroadcastExtension"

    /// Main app bundle ID, derived dynamically so SideStore/AltStore team-ID suffixes
    /// (e.g. `com.javaarchive.airwire.ABCDE12345`) are respected automatically.
    public static var mainBundleID: String {
        guard let current = Bundle.main.bundleIdentifier, !current.isEmpty else {
            return "com.javaarchive.airwire"
        }
        if current.hasSuffix(extensionSuffix) {
            return String(current.dropLast(extensionSuffix.count))
        }
        return current
    }

    /// Broadcast extension bundle ID matching the current signing/bundle prefix.
    public static var broadcastExtensionBundleID: String {
        "\(mainBundleID)\(extensionSuffix)"
    }

    /// App Group ID matching the current bundle prefix (handles SideStore/AltStore rewriting
    /// `group.com.javaarchive.airwire` -> `group.com.javaarchive.airwire.<TEAMID>`).
    public static var appGroupID: String {
        "group.\(mainBundleID)"
    }

    public static let legacyAppGroupID = "group.com.javaarchive.airwire"
    public static let configDefaultsKey = "airwire.config.v1"
    public static let targetsDefaultsKey = "airwire.targets.v1"
    public static let statsDefaultsKey = "airwire.stats.v1"
    public static let logsDefaultsKey = "airwire.logs.v1"
    public static var configChangedNotification: String { "\(mainBundleID).configChanged" }
    public static var broadcastStopNotification: String { "\(mainBundleID).stopBroadcast" }
    public static let stopRequestedAtDefaultsKey = "airwire.stopRequestedAt.v1"

    /// Uses the App Group container when available (signed installs / paid SideStore),
    /// and falls back gracefully to `UserDefaults.standard` (free SideStore / TrollStore / LiveContainer).
    public static var sharedDefaults: UserDefaults {
        if AirwireSharedContainer.containerURL != nil,
           let group = UserDefaults(suiteName: AirwireSharedContainer.resolvedAppGroupID) {
            return group
        }
        return UserDefaults.standard
    }
}

public enum AirwireCodec: String, Codable, CaseIterable, Identifiable {
    case none = "none"
    case opus = "opus"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .none: return "PCM (Uncompressed)"
        case .opus: return "Opus"
        }
    }
}

public enum AirwireOpusProfile: String, Codable, CaseIterable, Identifiable {
    case audio = "audio"
    case lowDelay = "lowdelay"
    case voip = "voip"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .audio: return "Audio (Music)"
        case .lowDelay: return "Low Delay"
        case .voip: return "VoIP"
        }
    }
}

public enum AirwireInputSource: String, Codable, CaseIterable, Identifiable {
    case systemBroadcast = "broadcast"
    case microphone = "microphone"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .systemBroadcast: return "System Audio"
        case .microphone: return "Mic / External Input"
        }
    }
}

public struct AirwireTarget: Codable, Identifiable, Equatable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int

    public init(id: UUID = UUID(), name: String, host: String, port: Int = 6969) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
    }

    public var addressString: String {
        if host.contains(":") && !host.hasPrefix("[") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }
}

public enum AirwirePreset: String, CaseIterable, Identifiable {
    case pcmDefault
    case opusMusic
    case gamingLowLatency
    case opusLowLatency

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .pcmDefault: return "PCM Default"
        case .opusMusic: return "Opus Music"
        case .gamingLowLatency: return "Gaming (2.5ms)"
        case .opusLowLatency: return "Opus Low-Latency"
        }
    }

    public var subtitle: String {
        switch self {
        case .pcmDefault: return "48 kHz · 10ms · Pacing · Repeat 2x"
        case .opusMusic: return "128 kbps · 10ms · Audio · Pacing · Repeat 2x"
        case .gamingLowLatency: return "PCM · 48 kHz · 2.5ms · Pacing · Repeat 1x"
        case .opusLowLatency: return "192 kbps · 2.5ms · Low Delay · Pacing · Repeat 2x"
        }
    }
}

public struct AirwireConfig: Codable, Equatable {
    // Target
    public var host: String
    public var port: Int

    // Audio & Codec (mirrors airwire Rust AudioConfig)
    public var sampleRate: Int
    public var frameSize: Int
    public var channels: Int
    public var codec: AirwireCodec
    public var stereoSwap: Bool

    // Opus options (mirrors src/opus.rs)
    public var opusProfile: AirwireOpusProfile
    /// Bitrate in kbps: >0 = kbps*1024 bps, 0 = OPUS_AUTO, <0 = OPUS_BITRATE_MAX
    public var opusBitrateKbps: Int
    public var opusFEC: Bool
    public var opusVBR: Bool
    /// Optional 0...100; nil leaves libopus default
    public var opusPacketLossPerc: Int?
    /// 0...10 (default 10)
    public var opusComplexity: Int

    // Network & Reliability
    public var packetPacing: Bool
    public var repeatPackets: Int
    public var wifiQoSVoicePriority: Bool

    // Live Volume & Gain
    /// 0.0 ... 1.0 (or up to 2.0 boost if desired)
    public var volume: Float
    public var logarithmicVolume: Bool
    public var muted: Bool

    // Capture & App Behavior
    public var inputSource: AirwireInputSource
    public var broadcastMixMic: Bool
    public var broadcastMicVolume: Float
    public var preferredMicInputUID: String?
    public var keepScreenAwake: Bool
    public var verboseLogging: Bool

    public init(
        host: String = "192.168.1.100",
        port: Int = 6969,
        sampleRate: Int = 48000,
        frameSize: Int = 480,
        channels: Int = 2,
        codec: AirwireCodec = .none,
        stereoSwap: Bool = false,
        opusProfile: AirwireOpusProfile = .audio,
        opusBitrateKbps: Int = 128,
        opusFEC: Bool = false,
        opusVBR: Bool = false,
        opusPacketLossPerc: Int? = nil,
        opusComplexity: Int = 10,
        packetPacing: Bool = true,
        repeatPackets: Int = 2,
        wifiQoSVoicePriority: Bool = true,
        volume: Float = 1.0,
        logarithmicVolume: Bool = true,
        muted: Bool = false,
        inputSource: AirwireInputSource = .systemBroadcast,
        broadcastMixMic: Bool = false,
        broadcastMicVolume: Float = 0.7,
        preferredMicInputUID: String? = nil,
        keepScreenAwake: Bool = false,
        verboseLogging: Bool = false
    ) {
        self.host = host
        self.port = port
        self.sampleRate = sampleRate
        self.frameSize = frameSize
        self.channels = channels
        self.codec = codec
        self.stereoSwap = stereoSwap
        self.opusProfile = opusProfile
        self.opusBitrateKbps = opusBitrateKbps
        self.opusFEC = opusFEC
        self.opusVBR = opusVBR
        self.opusPacketLossPerc = opusPacketLossPerc
        self.opusComplexity = opusComplexity
        self.packetPacing = packetPacing
        self.repeatPackets = repeatPackets
        self.wifiQoSVoicePriority = wifiQoSVoicePriority
        self.volume = volume
        self.logarithmicVolume = logarithmicVolume
        self.muted = muted
        self.inputSource = inputSource
        self.broadcastMixMic = broadcastMixMic
        self.broadcastMicVolume = broadcastMicVolume
        self.preferredMicInputUID = preferredMicInputUID
        self.keepScreenAwake = keepScreenAwake
        self.verboseLogging = verboseLogging
    }

    public mutating func apply(preset: AirwirePreset) {
        switch preset {
        case .pcmDefault:
            codec = .none
            sampleRate = 48000
            channels = 2
            frameSize = 480
            packetPacing = true
            repeatPackets = 2
        case .opusMusic:
            codec = .opus
            sampleRate = 48000
            channels = 2
            frameSize = 480
            opusProfile = .audio
            opusBitrateKbps = 128
            opusVBR = false
            opusFEC = false
            packetPacing = true
            repeatPackets = 2
        case .gamingLowLatency:
            codec = .none
            sampleRate = 48000
            channels = 2
            frameSize = 120
            packetPacing = true
            repeatPackets = 1
        case .opusLowLatency:
            codec = .opus
            sampleRate = 48000
            channels = 2
            frameSize = 120
            opusProfile = .lowDelay
            opusBitrateKbps = 192
            opusVBR = false
            opusFEC = false
            packetPacing = true
            repeatPackets = 2
        }
        sanitize()
    }

    public static let opusSupportedSampleRates: [Int] = [8000, 12000, 16000, 24000, 48000]
    public static let pcmSupportedSampleRates: [Int] = [44100, 48000]

    /// Valid Opus frame sizes (2.5, 5, 10, 20, 40, 60 ms) for a given sample rate.
    public static func validOpusFrameSizes(for sampleRate: Int) -> [Int] {
        let durationsMs: [Double] = [2.5, 5.0, 10.0, 20.0, 40.0, 60.0]
        return durationsMs.map { Int((Double(sampleRate) * $0 / 1000.0).rounded()) }
    }

    public var frameDurationMs: Double {
        guard sampleRate > 0 else { return 0 }
        return Double(frameSize) * 1000.0 / Double(sampleRate)
    }

    /// Computes the linear amplitude multiplier from volume + mute + log scaling.
    /// Uses a natural perceptual curve (approx -40 dB to 0 dB) when logarithmic is enabled.
    public var effectiveGainLinear: Float {
        if muted || volume <= 0.0001 { return 0.0 }
        let clamped = min(max(volume, 0.0), 2.0)
        if !logarithmicVolume {
            return clamped
        }
        if clamped <= 1.0 {
            // Perceptual exponential curve: (e^(3*v) - 1) / (e^3 - 1)
            let k: Float = 3.0
            return (exp(k * clamped) - 1.0) / (exp(k) - 1.0)
        } else {
            // Above 100% is linear boost up to 2x (+6 dB)
            return clamped
        }
    }

    public var sampleFrameSize: Int {
        frameSize * channels
    }

    public var pcmPayloadBytes: Int {
        frameSize * channels * 2
    }

    /// Enforces valid invariants (especially for libopus sample rates & frame sizes).
    public mutating func sanitize() {
        port = min(max(port, 1), 65535)
        channels = (channels == 1) ? 1 : 2
        repeatPackets = min(max(repeatPackets, 1), 5)
        opusComplexity = min(max(opusComplexity, 0), 10)
        volume = min(max(volume, 0.0), 2.0)
        broadcastMicVolume = min(max(broadcastMicVolume, 0.0), 2.0)
        if let perc = opusPacketLossPerc {
            opusPacketLossPerc = min(max(perc, 0), 100)
        }

        if codec == .opus {
            if !Self.opusSupportedSampleRates.contains(sampleRate) {
                sampleRate = 48000
            }
            let validFrames = Self.validOpusFrameSizes(for: sampleRate)
            if !validFrames.contains(frameSize) {
                // Pick closest valid Opus frame size (prefer 10ms = sampleRate / 100)
                frameSize = validFrames.min(by: { abs($0 - frameSize) < abs($1 - frameSize) }) ?? (sampleRate / 100)
            }
        } else {
            if sampleRate <= 0 { sampleRate = 48000 }
            frameSize = min(max(frameSize, 48), 4800)
        }
    }

    /// Generates the exact matching `airwire recieve` command for the receiver host.
    public var matchingReceiverCommand: String {
        var parts: [String] = ["airwire recieve"]
        let bindHost = host.contains(":") ? "[::]" : "0.0.0.0"
        parts.append("--addr \"\(bindHost):\(port)\"")
        if sampleRate != 48000 {
            parts.append("--sample-rate \(sampleRate)")
        }
        if channels != 2 {
            parts.append("--channels \(channels)")
        }
        if frameSize != 480 {
            parts.append("--frame-size \(frameSize)")
        }
        if codec == .opus {
            parts.append("--codec opus")
        }
        if packetPacing {
            parts.append("--packet-pacing")
        }
        return parts.joined(separator: " ")
    }

    public static func load(from defaults: UserDefaults = AirwireConstants.sharedDefaults) -> AirwireConfig {
        // Prefer direct App Group JSON file (bypasses cfprefsd on TrollStore)
        if var fileCfg = AirwireSharedContainer.readJSON(AirwireConfig.self, filename: "config.json") {
            fileCfg.sanitize()
            return fileCfg
        }
        if let data = defaults.data(forKey: AirwireConstants.configDefaultsKey),
           var decoded = try? JSONDecoder().decode(AirwireConfig.self, from: data) {
            decoded.sanitize()
            return decoded
        }
        if defaults != UserDefaults.standard,
           let data = UserDefaults.standard.data(forKey: AirwireConstants.configDefaultsKey),
           var decoded = try? JSONDecoder().decode(AirwireConfig.self, from: data) {
            decoded.sanitize()
            return decoded
        }
        return AirwireConfig()
    }

    public func save(to defaults: UserDefaults = AirwireConstants.sharedDefaults, notify: Bool = true) {
        var copy = self
        copy.sanitize()
        AirwireSharedContainer.writeJSON(copy, filename: "config.json")
        if let data = try? JSONEncoder().encode(copy) {
            defaults.set(data, forKey: AirwireConstants.configDefaultsKey)
            if defaults != UserDefaults.standard {
                UserDefaults.standard.set(data, forKey: AirwireConstants.configDefaultsKey)
            }
        }
        if notify {
            AirwireDarwinNotifier.post(name: AirwireConstants.configChangedNotification)
        }
    }
}

public enum AirwireTargetStore {
    public static func load(from defaults: UserDefaults = AirwireConstants.sharedDefaults) -> [AirwireTarget] {
        if let fileTargets = AirwireSharedContainer.readJSON([AirwireTarget].self, filename: "targets.json") {
            return fileTargets
        }
        if let data = defaults.data(forKey: AirwireConstants.targetsDefaultsKey),
           let targets = try? JSONDecoder().decode([AirwireTarget].self, from: data) {
            return targets
        }
        if defaults != UserDefaults.standard,
           let data = UserDefaults.standard.data(forKey: AirwireConstants.targetsDefaultsKey),
           let targets = try? JSONDecoder().decode([AirwireTarget].self, from: data) {
            return targets
        }
        return []
    }

    public static func save(_ targets: [AirwireTarget], to defaults: UserDefaults = AirwireConstants.sharedDefaults) {
        AirwireSharedContainer.writeJSON(targets, filename: "targets.json")
        if let data = try? JSONEncoder().encode(targets) {
            defaults.set(data, forKey: AirwireConstants.targetsDefaultsKey)
            if defaults != UserDefaults.standard {
                UserDefaults.standard.set(data, forKey: AirwireConstants.targetsDefaultsKey)
            }
        }
    }
}
