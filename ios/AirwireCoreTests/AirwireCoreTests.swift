import XCTest
import CoreMedia
import AVFoundation
import Darwin
@testable import Airwire

final class AirwireCoreTests: XCTestCase {

    func testPacketizerWithoutPacing() {
        let packetizer = AirwirePacketizer()
        let payload: [UInt8] = [0xAA, 0xBB, 0xCC, 0xDD]
        let packet = packetizer.buildPacket(payload: payload, packetPacing: false)

        XCTAssertEqual(packet.count, 2 + payload.count)
        XCTAssertEqual(packet[0], 13)
        XCTAssertEqual(packet[1], 37)
        XCTAssertEqual(Array(packet[2...]), payload)
    }

    func testPacketizerWithPacingStartsAtMinusOneBigEndian() {
        let packetizer = AirwirePacketizer()
        let payload: [UInt8] = [1, 2, 3, 4]

        // Packet 0: ID = -1 (0xFF x 8)
        let pkt0 = packetizer.buildPacket(payload: payload, packetPacing: true)
        XCTAssertEqual(pkt0.count, 2 + 8 + 4)
        XCTAssertEqual(pkt0[0], 13)
        XCTAssertEqual(pkt0[1], 37)
        XCTAssertEqual(Array(pkt0[2..<10]), [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        XCTAssertEqual(Array(pkt0[10...]), payload)

        // Packet 1: ID = 0
        let pkt1 = packetizer.buildPacket(payload: payload, packetPacing: true)
        XCTAssertEqual(Array(pkt1[2..<10]), [0, 0, 0, 0, 0, 0, 0, 0])

        // Packet 2: ID = 1
        let pkt2 = packetizer.buildPacket(payload: payload, packetPacing: true)
        XCTAssertEqual(Array(pkt2[2..<10]), [0, 0, 0, 0, 0, 0, 0, 1])
    }

    func testPCMEncoderMatchesRustByteForByte() throws {
        let encoder = AirwirePCMEncoder()
        let input: [Float] = [-1.5, -1.0, -0.5, 0.0, 0.5, 1.0, 1.5]
        var output: [UInt8] = []
        try encoder.encode(input: input, output: &output)

        // Expected Int16 values: clamp(-1, 1) * 32767.0 truncated to Int16, Little-Endian
        let expectedI16: [Int16] = [-32767, -32767, -16383, 0, 16383, 32767, 32767]
        XCTAssertEqual(output.count, expectedI16.count * 2)
        for (i, exp) in expectedI16.enumerated() {
            let lo = UInt16(output[i * 2])
            let hi = UInt16(output[i * 2 + 1]) << 8
            let decoded = Int16(bitPattern: lo | hi)
            XCTAssertEqual(decoded, exp, "Mismatch at sample \(i)")
        }
    }

    func testOpusEncoderRoundtripAndSettings() throws {
        let configs: [AirwireConfig] = [
            AirwireConfig(sampleRate: 48000, frameSize: 480, channels: 2, codec: .opus, opusProfile: .audio, opusBitrateKbps: 128, opusFEC: false, opusVBR: false),
            AirwireConfig(sampleRate: 48000, frameSize: 120, channels: 2, codec: .opus, opusProfile: .lowDelay, opusBitrateKbps: 192, opusFEC: true, opusVBR: true, opusPacketLossPerc: 5),
            AirwireConfig(sampleRate: 48000, frameSize: 960, channels: 1, codec: .opus, opusProfile: .voip, opusBitrateKbps: 0),
            AirwireConfig(sampleRate: 48000, frameSize: 480, channels: 2, codec: .opus, opusProfile: .audio, opusBitrateKbps: -1)
        ]

        for cfg in configs {
            let encoder = try AirwireOpusEncoder(config: cfg)
            let decoder = try AirwireOpusDecoder(sampleRate: cfg.sampleRate, channels: cfg.channels)

            // Generate a 440 Hz sine wave
            var frame = [Float](repeating: 0, count: cfg.frameSize * cfg.channels)
            for i in 0..<cfg.frameSize {
                let s = Float(sin(2.0 * Double.pi * 440.0 * Double(i) / Double(cfg.sampleRate))) * 0.5
                for ch in 0..<cfg.channels {
                    frame[i * cfg.channels + ch] = s
                }
            }

            var encoded: [UInt8] = []
            try encoder.encode(input: frame, output: &encoded)
            XCTAssertGreaterThan(encoded.count, 0)
            XCTAssertLessThan(encoded.count, 4000)

            let decoded = try decoder.decode(input: encoded, frameSize: cfg.frameSize, fec: false)
            XCTAssertEqual(decoded.count, cfg.frameSize * cfg.channels)
        }
    }

    func testStereoSwapMatchesRust() {
        let accumulator = AudioFrameAccumulator(sampleRate: 48000, channels: 2, frameSize: 4)
        let samples: [Float] = [0.1, 0.9, 0.2, 0.8, 0.3, 0.7, 0.4, 0.6]
        var captured: [[Float]] = []

        accumulator.pushInterleavedFloats(samples, gain: 1.0, stereoSwap: true) { frame in
            captured.append(frame)
        }

        XCTAssertEqual(captured.count, 1)
        let expected: [Float] = [0.9, 0.1, 0.8, 0.2, 0.7, 0.3, 0.6, 0.4]
        for (a, b) in zip(captured[0], expected) {
            XCTAssertEqual(a, b, accuracy: 1e-6)
        }
    }

    func testReplayKitBigEndianInt16ExtractionAndResampling() throws {
        // ReplayKit delivers Big-Endian 16-bit signed integer PCM (often 44.1 kHz or 48 kHz)
        let inFrames = 441 // 10ms at 44100 Hz
        let inChannels = 2
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 44100,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(inChannels * 2),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(inChannels * 2),
            mChannelsPerFrame: UInt32(inChannels),
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var formatDesc: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDesc
        )
        XCTAssertEqual(fmtStatus, noErr)
        guard let desc = formatDesc else { return XCTFail("Missing format desc") }

        var rawBytes = [UInt8](repeating: 0, count: inFrames * inChannels * 2)
        for f in 0..<inFrames {
            let valL = Int16(16384).bigEndian // ~0.5
            let valR = Int16(-16384).bigEndian // ~-0.5
            let idx = f * 4
            rawBytes[idx] = UInt8(truncatingIfNeeded: valL)
            rawBytes[idx + 1] = UInt8(truncatingIfNeeded: valL >> 8)
            rawBytes[idx + 2] = UInt8(truncatingIfNeeded: valR)
            rawBytes[idx + 3] = UInt8(truncatingIfNeeded: valR >> 8)
        }

        var blockBuffer: CMBlockBuffer?
        let blkStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: rawBytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: rawBytes.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        XCTAssertEqual(blkStatus, kCMBlockBufferNoErr)
        guard let block = blockBuffer else { return XCTFail("Missing block buffer") }

        rawBytes.withUnsafeBytes { ptr in
            _ = CMBlockBufferReplaceDataBytes(
                with: ptr.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: rawBytes.count
            )
        }

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: desc,
            sampleCount: inFrames,
            presentationTimeStamp: CMTime(value: 0, timescale: 44100),
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        XCTAssertEqual(sbStatus, noErr)
        guard let sb = sampleBuffer else { return XCTFail("Missing sample buffer") }

        let accumulator = AudioFrameAccumulator(sampleRate: 48000, channels: 2, frameSize: 480)
        guard let resampled = accumulator.extractInterleavedFloats(from: sb) else {
            return XCTFail("Failed to extract Big-Endian Int16 sample buffer")
        }

        // 441 frames @ 44.1kHz -> ~480 frames @ 48kHz -> ~960 interleaved samples
        XCTAssertGreaterThan(resampled.count, 850)
        // Check middle samples have positive Left (~+0.5) and negative Right (~-0.5)
        let midFrame = (resampled.count / 2) & ~1
        XCTAssertGreaterThan(resampled[midFrame], 0.35)
        XCTAssertLessThan(resampled[midFrame + 1], -0.35)
    }

    func testConfigSanitizeAndReceiverCommand() {
        var cfg = AirwireConfig()
        cfg.codec = .opus
        cfg.sampleRate = 44100 // invalid for Opus -> must sanitize to 48000
        cfg.frameSize = 500    // invalid for Opus -> must snap to 480
        cfg.port = 6969
        cfg.packetPacing = true
        cfg.opusFEC = true
        cfg.sanitize()

        XCTAssertEqual(cfg.sampleRate, 48000)
        XCTAssertEqual(cfg.frameSize, 480)
        // Must NOT include --fec on receiver (src/opus.rs decode_float treats fec=true as loss concealment)
        XCTAssertEqual(
            cfg.matchingReceiverCommand,
            "airwire recieve --addr \"0.0.0.0:6969\" --codec opus --packet-pacing"
        )

        // IPv6 target should bind [::] on receiver
        cfg.host = "fe80::1"
        XCTAssertEqual(
            cfg.matchingReceiverCommand,
            "airwire recieve --addr \"[::]:6969\" --codec opus --packet-pacing"
        )
    }

    func testUDPLoopbackPacketTransmission() throws {
        // Bind a local UDP receiver socket on 127.0.0.1:0
        let recvFD = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        XCTAssertGreaterThanOrEqual(recvFD, 0)
        defer { Darwin.close(recvFD) }

        var bindAddr = sockaddr_in()
        bindAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        bindAddr.sin_family = sa_family_t(AF_INET)
        bindAddr.sin_port = 0
        bindAddr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &bindAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(recvFD, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)

        var actualAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &actualAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(recvFD, sa, &addrLen)
            }
        }
        XCTAssertEqual(nameRes, 0)
        let boundPort = Int(UInt16(bigEndian: actualAddr.sin_port))
        XCTAssertGreaterThan(boundPort, 0)

        // Set 1s recv timeout
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(recvFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let client = AirwireUDPClient()
        try client.connect(host: "127.0.0.1", port: boundPort, wifiQoSVoicePriority: true)
        defer { client.close() }

        let packetizer = AirwirePacketizer()
        let pcm = AirwirePCMEncoder()
        var encoded: [UInt8] = []
        try pcm.encode(input: [0.5, -0.5, 1.0, -1.0], output: &encoded)
        let pkt = packetizer.buildPacket(payload: encoded, packetPacing: true)
        try client.send(pkt)

        var recvBuf = [UInt8](repeating: 0, count: 256)
        let n = Darwin.recv(recvFD, &recvBuf, recvBuf.count, 0)
        XCTAssertEqual(n, pkt.count)
        XCTAssertEqual(Array(recvBuf[0..<n]), pkt)
    }

    func testLocalIPCConfigStatsLogAndAuthenticatedStop() {
        let appPort: UInt16 = 49310
        let extPort: UInt16 = 49311

        var expectedConfig = AirwireConfig()
        expectedConfig.host = "192.168.68.106"
        expectedConfig.port = 6969
        expectedConfig.codec = .opus
        expectedConfig.packetPacing = true

        let statsExpectation = expectation(description: "Receive stats over localhost IPC")
        let logExpectation = expectation(description: "Receive log over localhost IPC")
        let stopExpectation = expectation(description: "Receive authenticated stop over localhost IPC")

        let server = AirwireAppIPCServer(appPort: appPort, extPort: extPort)
        server.configProvider = { expectedConfig }
        server.onStats = { stats in
            if stats.isStreaming && stats.packetsSent == 42 {
                statsExpectation.fulfill()
            }
        }
        server.onLog = { entry in
            if entry.message == "IPC test log" {
                logExpectation.fulfill()
            }
        }
        server.start()
        defer { server.stop() }

        let client = AirwireExtensionIPCClient(appPort: appPort, extPort: extPort)
        defer { client.stop() }

        let fetched = client.fetchConfigFromApp(timeoutMs: 500)
        XCTAssertNotNil(fetched)
        XCTAssertEqual(fetched?.host, "192.168.68.106")
        XCTAssertEqual(fetched?.port, 6969)
        XCTAssertEqual(fetched?.codec, .opus)
        XCTAssertEqual(fetched?.packetPacing, true)

        client.startListening(
            onConfig: { _ in },
            onStop: { stopExpectation.fulfill() }
        )

        var stats = AirwireLiveStats()
        stats.isStreaming = true
        stats.packetsSent = 42
        client.sendStats(stats)
        client.sendLog(AirwireLogEntry(level: .info, message: "IPC test log"))
        server.sendStop()

        wait(for: [statsExpectation, logExpectation, stopExpectation], timeout: 2.0)
    }
}
