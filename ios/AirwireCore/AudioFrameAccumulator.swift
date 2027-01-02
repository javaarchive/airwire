import Foundation
import AVFoundation
import CoreMedia

/// Thread-safe ring buffer for optional microphone mixing in ReplayKit broadcasts.
public final class AirwireMicMixBuffer {
    private var ring: [Float]
    private var readIndex: Int = 0
    private var writeIndex: Int = 0
    private var count: Int = 0
    private let capacity: Int
    private let lock = NSLock()

    public init(capacitySamples: Int = 48000 * 2) {
        self.capacity = max(capacitySamples, 4096)
        self.ring = [Float](repeating: 0, count: self.capacity)
    }

    public func push(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        for s in samples {
            ring[writeIndex] = s
            writeIndex = (writeIndex + 1) % capacity
            if count == capacity {
                readIndex = (readIndex + 1) % capacity
            } else {
                count += 1
            }
        }
    }

    /// Mixes available mic samples into `target` in-place with `gain` and soft clamping.
    public func mixInto(_ target: inout [Float], gain: Float) {
        guard gain > 0.0001 else { return }
        lock.lock()
        defer { lock.unlock() }
        let n = min(count, target.count)
        for i in 0..<n {
            let mixed = target[i] + ring[readIndex] * gain
            target[i] = max(-1.0, min(1.0, mixed))
            readIndex = (readIndex + 1) % capacity
        }
        count -= n
    }

    public func clear() {
        lock.lock()
        readIndex = 0
        writeIndex = 0
        count = 0
        lock.unlock()
    }
}

/// Converts incoming CoreMedia (`CMSampleBuffer` from ReplayKit) or `AVAudioPCMBuffer`
/// (from `AVAudioEngine`) into exact interleaved Float32 frames of `frameSize * channels`
/// at `targetSampleRate`, handling:
/// - Big-Endian & Little-Endian Int16 / Int32 / Float32 (ReplayKit delivers Big-Endian Int16!)
/// - Interleaved & Non-Interleaved layouts
/// - Mono <-> Stereo channel conversion
/// - Sample-rate resampling via `AVAudioConverter` when input rate != target rate
/// - Live volume/gain scaling, stereo swap, and L/R peak/RMS level metering.
public final class AudioFrameAccumulator {
    public let targetSampleRate: Int
    public let targetChannels: Int
    public let frameSize: Int
    public let sampleFrameSize: Int

    private var frameBuffer: [Float]
    private var bufferPos: Int = 0

    // Cached resampler (rebuilt only when input sample rate changes)
    private var cachedInputSampleRate: Double = 0
    private var resampler: AVAudioConverter?
    private var resamplerInputFormat: AVAudioFormat?
    private var resamplerOutputFormat: AVAudioFormat?

    // Scratch buffers to avoid per-callback allocations
    private var convertedInterleaved: [Float] = []

    public private(set) var lastInputFormatDescription: String = ""
    public private(set) var levelLeft: Float = 0
    public private(set) var levelRight: Float = 0

    public init(sampleRate: Int, channels: Int, frameSize: Int) {
        self.targetSampleRate = sampleRate
        self.targetChannels = channels
        self.frameSize = frameSize
        self.sampleFrameSize = frameSize * channels
        self.frameBuffer = [Float](repeating: 0, count: self.sampleFrameSize)
    }

    public func reset() {
        bufferPos = 0
        levelLeft = 0
        levelRight = 0
    }

    /// Converts a `CMSampleBuffer` (such as ReplayKit `audioApp` or `audioMic`) to
    /// target-rate, target-channel interleaved Float32 samples.
    public func extractInterleavedFloats(from sampleBuffer: CMSampleBuffer) -> [Float]? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }
        let asbd = asbdPtr.pointee
        let numFrames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard numFrames > 0, asbd.mChannelsPerFrame > 0, asbd.mSampleRate > 0 else { return nil }

        let inChannels = Int(asbd.mChannelsPerFrame)
        let inRate = asbd.mSampleRate
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isBigEndian = (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)

        lastInputFormatDescription = "\(Int(inRate))Hz \(inChannels)ch \(bits)b \(isFloat ? "f" : "i")\(isBigEndian ? "BE" : "LE")\(isNonInterleaved ? " NI" : " I")"

        // Determine required AudioBufferList size
        var blockBuffer: CMBlockBuffer?
        var bufferListSizeNeeded: Int = 0
        let probeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSizeNeeded,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: 0,
            blockBufferOut: nil
        )
        guard probeStatus == noErr, bufferListSizeNeeded > 0 else { return nil }

        let ablRaw = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSizeNeeded,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { ablRaw.deallocate() }
        let ablPtr = ablRaw.bindMemory(to: AudioBufferList.self, capacity: 1)

        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSizeNeeded,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }
        let audioBuffers = UnsafeMutableAudioBufferListPointer(ablPtr)

        // Decode into interleaved Float32 at input sample rate & input channel count
        var decoded = [Float](repeating: 0, count: numFrames * inChannels)

        if isNonInterleaved {
            for ch in 0..<min(inChannels, audioBuffers.count) {
                guard let data = audioBuffers[ch].mData else { continue }
                let byteLen = Int(audioBuffers[ch].mDataByteSize)
                let framesInBuf = min(numFrames, byteLen / max(bits / 8, 1))
                decodeChannelSamples(
                    data: data,
                    sampleCount: framesInBuf,
                    isFloat: isFloat,
                    isSignedInt: isSignedInt,
                    isBigEndian: isBigEndian,
                    bits: bits
                ) { frameIdx, sample in
                    decoded[frameIdx * inChannels + ch] = sample
                }
            }
        } else {
            guard let first = audioBuffers.first, let data = first.mData else { return nil }
            let totalSamples = min(numFrames * inChannels, Int(first.mDataByteSize) / max(bits / 8, 1))
            decodeChannelSamples(
                data: data,
                sampleCount: totalSamples,
                isFloat: isFloat,
                isSignedInt: isSignedInt,
                isBigEndian: isBigEndian,
                bits: bits
            ) { sampleIdx, sample in
                decoded[sampleIdx] = sample
            }
        }

        return normalizeChannelsAndRate(
            interleaved: decoded,
            frameCount: numFrames,
            inChannels: inChannels,
            inSampleRate: inRate
        )
    }

    /// Converts an `AVAudioPCMBuffer` (from `AVAudioEngine` mic tap) into
    /// target-rate, target-channel interleaved Float32 samples.
    public func extractInterleavedFloats(from pcmBuffer: AVAudioPCMBuffer) -> [Float]? {
        let format = pcmBuffer.format
        let numFrames = Int(pcmBuffer.frameLength)
        let inChannels = Int(format.channelCount)
        let inRate = format.sampleRate
        guard numFrames > 0, inChannels > 0, inRate > 0 else { return nil }

        lastInputFormatDescription = "\(Int(inRate))Hz \(inChannels)ch \(format.commonFormat == .pcmFormatFloat32 ? "32f" : "pcm")"

        var decoded = [Float](repeating: 0, count: numFrames * inChannels)

        if let floatData = pcmBuffer.floatChannelData {
            if format.isInterleaved {
                let ptr = floatData[0]
                for i in 0..<(numFrames * inChannels) {
                    decoded[i] = ptr[i]
                }
            } else {
                for ch in 0..<inChannels {
                    let chPtr = floatData[ch]
                    for f in 0..<numFrames {
                        decoded[f * inChannels + ch] = chPtr[f]
                    }
                }
            }
        } else if let int16Data = pcmBuffer.int16ChannelData {
            let scale: Float = 1.0 / 32768.0
            if format.isInterleaved {
                let ptr = int16Data[0]
                for i in 0..<(numFrames * inChannels) {
                    decoded[i] = Float(ptr[i]) * scale
                }
            } else {
                for ch in 0..<inChannels {
                    let chPtr = int16Data[ch]
                    for f in 0..<numFrames {
                        decoded[f * inChannels + ch] = Float(chPtr[f]) * scale
                    }
                }
            }
        } else {
            return nil
        }

        return normalizeChannelsAndRate(
            interleaved: decoded,
            frameCount: numFrames,
            inChannels: inChannels,
            inSampleRate: inRate
        )
    }

    /// Feeds interleaved Float32 samples (already at `targetSampleRate` and `targetChannels`)
    /// through volume, optional mic mix, stereo swap, and frame accumulation.
    /// Calls `onFrame` for every complete `frameSize * targetChannels` frame.
    public func pushInterleavedFloats(
        _ samples: [Float],
        gain: Float,
        stereoSwap: Bool,
        micMixBuffer: AirwireMicMixBuffer? = nil,
        micMixGain: Float = 0,
        onFrame: ([Float]) -> Void
    ) {
        guard !samples.isEmpty else { return }

        convertedInterleaved = samples
        if let micMixBuffer = micMixBuffer, micMixGain > 0.0001 {
            micMixBuffer.mixInto(&convertedInterleaved, gain: micMixGain)
        }

        var peakL: Float = 0
        var peakR: Float = 0
        let swapActive = stereoSwap && targetChannels == 2

        for i in 0..<convertedInterleaved.count {
            let scaled = max(-1.0, min(1.0, convertedInterleaved[i] * gain))
            let absVal = abs(scaled)
            if targetChannels == 2 {
                if (i & 1) == 0 {
                    if absVal > peakL { peakL = absVal }
                } else {
                    if absVal > peakR { peakR = absVal }
                }
            } else {
                if absVal > peakL { peakL = absVal }
                peakR = peakL
            }

            let writePos: Int
            if swapActive {
                writePos = (bufferPos & 1) == 0 ? (bufferPos + 1) : (bufferPos - 1)
            } else {
                writePos = bufferPos
            }
            frameBuffer[writePos] = scaled
            bufferPos += 1

            if bufferPos >= sampleFrameSize {
                onFrame(frameBuffer)
                bufferPos = 0
            }
        }

        // Smooth meter decay
        levelLeft = max(peakL, levelLeft * 0.7)
        levelRight = max(peakR, levelRight * 0.7)
    }

    // MARK: - Private helpers

    private func decodeChannelSamples(
        data: UnsafeMutableRawPointer,
        sampleCount: Int,
        isFloat: Bool,
        isSignedInt: Bool,
        isBigEndian: Bool,
        bits: Int,
        write: (Int, Float) -> Void
    ) {
        if isFloat && bits == 32 {
            if isBigEndian {
                let ptr = data.bindMemory(to: UInt32.self, capacity: sampleCount)
                for i in 0..<sampleCount {
                    let bits32 = UInt32(bigEndian: ptr[i])
                    write(i, Float(bitPattern: bits32))
                }
            } else {
                let ptr = data.bindMemory(to: Float.self, capacity: sampleCount)
                for i in 0..<sampleCount {
                    write(i, ptr[i])
                }
            }
        } else if isSignedInt && bits == 16 {
            let ptr = data.bindMemory(to: Int16.self, capacity: sampleCount)
            let scale: Float = 1.0 / 32768.0
            if isBigEndian {
                for i in 0..<sampleCount {
                    write(i, Float(Int16(bigEndian: ptr[i])) * scale)
                }
            } else {
                for i in 0..<sampleCount {
                    write(i, Float(Int16(littleEndian: ptr[i])) * scale)
                }
            }
        } else if isSignedInt && bits == 32 {
            let ptr = data.bindMemory(to: Int32.self, capacity: sampleCount)
            let scale: Float = 1.0 / 2147483648.0
            if isBigEndian {
                for i in 0..<sampleCount {
                    write(i, Float(Int32(bigEndian: ptr[i])) * scale)
                }
            } else {
                for i in 0..<sampleCount {
                    write(i, Float(Int32(littleEndian: ptr[i])) * scale)
                }
            }
        }
    }

    private func normalizeChannelsAndRate(
        interleaved: [Float],
        frameCount: Int,
        inChannels: Int,
        inSampleRate: Double
    ) -> [Float] {
        // 1. Match channel count
        let channelMatched: [Float]
        if inChannels == targetChannels {
            channelMatched = interleaved
        } else if inChannels == 1 && targetChannels == 2 {
            var stereo = [Float](repeating: 0, count: frameCount * 2)
            for f in 0..<frameCount {
                let s = interleaved[f]
                stereo[f * 2] = s
                stereo[f * 2 + 1] = s
            }
            channelMatched = stereo
        } else if inChannels >= 2 && targetChannels == 1 {
            var mono = [Float](repeating: 0, count: frameCount)
            for f in 0..<frameCount {
                mono[f] = 0.5 * (interleaved[f * inChannels] + interleaved[f * inChannels + 1])
            }
            channelMatched = mono
        } else {
            var out = [Float](repeating: 0, count: frameCount * targetChannels)
            for f in 0..<frameCount {
                for c in 0..<targetChannels {
                    out[f * targetChannels + c] = interleaved[f * inChannels + min(c, inChannels - 1)]
                }
            }
            channelMatched = out
        }

        // 2. Resample if sample rate differs
        let targetRateDouble = Double(targetSampleRate)
        if abs(inSampleRate - targetRateDouble) < 1.0 {
            return channelMatched
        }

        return resample(interleaved: channelMatched, frameCount: frameCount, fromRate: inSampleRate)
    }

    private func resample(interleaved: [Float], frameCount: Int, fromRate: Double) -> [Float] {
        if cachedInputSampleRate != fromRate || resampler == nil {
            let inFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: fromRate,
                channels: AVAudioChannelCount(targetChannels),
                interleaved: true
            )
            let outFmt = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: Double(targetSampleRate),
                channels: AVAudioChannelCount(targetChannels),
                interleaved: true
            )
            if let inFmt = inFmt, let outFmt = outFmt, let conv = AVAudioConverter(from: inFmt, to: outFmt) {
                conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
                self.resamplerInputFormat = inFmt
                self.resamplerOutputFormat = outFmt
                self.resampler = conv
                self.cachedInputSampleRate = fromRate
            }
        }

        guard let conv = resampler,
              let inFmt = resamplerInputFormat,
              let outFmt = resamplerOutputFormat,
              let inBuf = AVAudioPCMBuffer(pcmFormat: inFmt, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return interleaved
        }

        inBuf.frameLength = AVAudioFrameCount(frameCount)
        if let dst = inBuf.floatChannelData?[0] {
            interleaved.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst.update(from: base, count: frameCount * targetChannels)
                }
            }
        }

        let ratio = Double(targetSampleRate) / fromRate
        let outCap = AVAudioFrameCount(ceil(Double(frameCount) * ratio) + 32)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: outCap) else {
            return interleaved
        }

        var provided = false
        var error: NSError?
        let status = conv.convert(to: outBuf, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuf
        }

        guard status != .error, error == nil, outBuf.frameLength > 0,
              let outPtr = outBuf.floatChannelData?[0] else {
            return interleaved
        }

        let outSamples = Int(outBuf.frameLength) * targetChannels
        return Array(UnsafeBufferPointer(start: outPtr, count: outSamples))
    }
}
