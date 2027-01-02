import Foundation
import COpus

public enum AirwireEncoderError: Error, LocalizedError {
    case invalidFrameSize(expected: Int, actual: Int)
    case opusInitFailed(code: Int32)
    case opusCtlFailed(setting: String, code: Int32)
    case opusEncodeFailed(code: Int32)
    case opusDecodeFailed(code: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidFrameSize(let expected, let actual):
            return "Invalid frame size: expected \(expected) samples, got \(actual)"
        case .opusInitFailed(let code):
            return "Opus encoder init failed (code \(code): \(Self.opusErrorString(code)))"
        case .opusCtlFailed(let setting, let code):
            return "Opus ctl '\(setting)' failed (code \(code): \(Self.opusErrorString(code)))"
        case .opusEncodeFailed(let code):
            return "Opus encode failed (code \(code): \(Self.opusErrorString(code)))"
        case .opusDecodeFailed(let code):
            return "Opus decode failed (code \(code): \(Self.opusErrorString(code)))"
        }
    }

    private static func opusErrorString(_ code: Int32) -> String {
        if let cStr = opus_strerror(code) {
            return String(cString: cStr)
        }
        return "unknown"
    }
}

public protocol AirwireAudioEncoder: AnyObject {
    /// Encodes `input` (interleaved Float32 samples of length `frameSize * channels`)
    /// into `output` (resized to exact encoded byte length).
    func encode(input: [Float], output: inout [UInt8]) throws
}

/// Exact match to `src/audio.rs` `PCMCodec`:
/// `let pre = sample.max(-1.0).min(1.0) * 32767.0;`
/// `let sample_i16: i16 = pre as i16;`
/// `output.write_i16::<LittleEndian>(sample_i16)`
public final class AirwirePCMEncoder: AirwireAudioEncoder {
    public init() {}

    public func encode(input: [Float], output: inout [UInt8]) throws {
        let byteCount = input.count * 2
        if output.count != byteCount {
            output = [UInt8](repeating: 0, count: byteCount)
        }
        input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                guard let src = inPtr.baseAddress, let dst = outPtr.baseAddress else { return }
                for i in 0..<input.count {
                    let clamped = max(-1.0 as Float, min(1.0 as Float, src[i]))
                    let sampleI16 = Int16(clamped * 32767.0)
                    let le = sampleI16.littleEndian
                    dst[i * 2] = UInt8(truncatingIfNeeded: le)
                    dst[i * 2 + 1] = UInt8(truncatingIfNeeded: le >> 8)
                }
            }
        }
    }
}

/// Exact match to `src/opus.rs` `OpusCodec` using native `libopus` 1.5.2.
public final class AirwireOpusEncoder: AirwireAudioEncoder {
    private var encoder: OpaquePointer?
    private let channels: Int32
    private let frameSize: Int32
    private let maxPacketBytes: Int32

    public init(config: AirwireConfig) throws {
        let sampleRate = Int32(config.sampleRate)
        let channels = Int32(config.channels)
        let application: Int32
        switch config.opusProfile {
        case .audio:
            application = OPUS_APPLICATION_AUDIO
        case .lowDelay:
            application = OPUS_APPLICATION_RESTRICTED_LOWDELAY
        case .voip:
            application = OPUS_APPLICATION_VOIP
        }

        var error: Int32 = OPUS_OK
        guard let enc = opus_encoder_create(sampleRate, channels, application, &error), error == OPUS_OK else {
            throw AirwireEncoderError.opusInitFailed(code: error)
        }
        self.encoder = enc
        self.channels = channels
        self.frameSize = Int32(config.frameSize)
        // Match Rust airwire's exact receiver payload buffer limit (frame_size * channels * 2)
        // so short frames at Max bitrate are never truncated by the receiver.
        self.maxPacketBytes = Int32(max(config.pcmPayloadBytes, 128))

        // Bitrate: matches src/opus.rs exactly
        let bitrateParam: Int32
        if config.opusBitrateKbps == 0 {
            bitrateParam = OPUS_AUTO
        } else if config.opusBitrateKbps < 0 {
            bitrateParam = OPUS_BITRATE_MAX
        } else {
            bitrateParam = Int32(1024 * config.opusBitrateKbps)
        }
        let brErr = airwire_opus_set_bitrate(enc, bitrateParam)
        if brErr != OPUS_OK {
            opus_encoder_destroy(enc)
            self.encoder = nil
            throw AirwireEncoderError.opusCtlFailed(setting: "bitrate", code: brErr)
        }

        let fecErr = airwire_opus_set_inband_fec(enc, config.opusFEC ? 1 : 0)
        if fecErr != OPUS_OK {
            opus_encoder_destroy(enc)
            self.encoder = nil
            throw AirwireEncoderError.opusCtlFailed(setting: "inband_fec", code: fecErr)
        }

        let vbrErr = airwire_opus_set_vbr(enc, config.opusVBR ? 1 : 0)
        if vbrErr != OPUS_OK {
            opus_encoder_destroy(enc)
            self.encoder = nil
            throw AirwireEncoderError.opusCtlFailed(setting: "vbr", code: vbrErr)
        }

        if let perc = config.opusPacketLossPerc {
            let plErr = airwire_opus_set_packet_loss_perc(enc, Int32(min(max(perc, 0), 100)))
            if plErr != OPUS_OK {
                opus_encoder_destroy(enc)
                self.encoder = nil
                throw AirwireEncoderError.opusCtlFailed(setting: "packet_loss_perc", code: plErr)
            }
        }

        let compErr = airwire_opus_set_complexity(enc, Int32(min(max(config.opusComplexity, 0), 10)))
        if compErr != OPUS_OK {
            opus_encoder_destroy(enc)
            self.encoder = nil
            throw AirwireEncoderError.opusCtlFailed(setting: "complexity", code: compErr)
        }
    }

    deinit {
        if let enc = encoder {
            opus_encoder_destroy(enc)
            encoder = nil
        }
    }

    public func encode(input: [Float], output: inout [UInt8]) throws {
        guard let enc = encoder else {
            throw AirwireEncoderError.opusEncodeFailed(code: OPUS_INVALID_STATE)
        }
        let expectedSamples = Int(frameSize * channels)
        guard input.count == expectedSamples else {
            throw AirwireEncoderError.invalidFrameSize(expected: expectedSamples, actual: input.count)
        }
        if output.count < Int(maxPacketBytes) {
            output = [UInt8](repeating: 0, count: Int(maxPacketBytes))
        }
        let encodedBytes: Int32 = input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                guard let inBase = inPtr.baseAddress, let outBase = outPtr.baseAddress else {
                    return OPUS_BAD_ARG
                }
                return opus_encode_float(
                    enc,
                    inBase,
                    frameSize,
                    outBase,
                    maxPacketBytes
                )
            }
        }
        if encodedBytes < 0 {
            throw AirwireEncoderError.opusEncodeFailed(code: encodedBytes)
        }
        output.removeSubrange(Int(encodedBytes)..<output.count)
    }
}

/// Helper decoder primarily for unit-testing Opus wire compatibility.
public final class AirwireOpusDecoder {
    private var decoder: OpaquePointer?
    private let channels: Int32

    public init(sampleRate: Int, channels: Int) throws {
        var error: Int32 = OPUS_OK
        guard let dec = opus_decoder_create(Int32(sampleRate), Int32(channels), &error), error == OPUS_OK else {
            throw AirwireEncoderError.opusInitFailed(code: error)
        }
        self.decoder = dec
        self.channels = Int32(channels)
    }

    deinit {
        if let dec = decoder {
            opus_decoder_destroy(dec)
            decoder = nil
        }
    }

    public func decode(input: [UInt8], frameSize: Int, fec: Bool = false) throws -> [Float] {
        guard let dec = decoder else {
            throw AirwireEncoderError.opusDecodeFailed(code: OPUS_INVALID_STATE)
        }
        var output = [Float](repeating: 0, count: frameSize * Int(channels))
        let decodedSamples: Int32 = input.withUnsafeBufferPointer { inPtr in
            output.withUnsafeMutableBufferPointer { outPtr in
                guard let outBase = outPtr.baseAddress else {
                    return OPUS_BAD_ARG
                }
                return opus_decode_float(
                    dec,
                    inPtr.baseAddress,
                    Int32(input.count),
                    outBase,
                    Int32(frameSize),
                    fec ? 1 : 0
                )
            }
        }
        if decodedSamples < 0 {
            throw AirwireEncoderError.opusDecodeFailed(code: decodedSamples)
        }
        return output
    }
}

public enum AirwireEncoderFactory {
    public static func makeEncoder(for config: AirwireConfig) throws -> AirwireAudioEncoder {
        switch config.codec {
        case .none:
            return AirwirePCMEncoder()
        case .opus:
            return try AirwireOpusEncoder(config: config)
        }
    }
}
