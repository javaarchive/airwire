import Foundation

/// Implements the exact Airwire UDP packet format from `src/main.rs`:
/// - Bytes 0..2: magic signature `[13, 37]` (`0x0D, 0x25`)
/// - Optional Bytes 2..10 (when `packetPacing` is enabled): Big-Endian `Int64` packet ID
///   starting at `-1`, incrementing by `1` per frame, rolling over to `-2` when `> Int64.max - 16`.
/// - Remaining bytes: encoded audio frame (PCM 16-bit LE or raw Opus packet).
public final class AirwirePacketizer {
    public static let signatureByte0: UInt8 = 13
    public static let signatureByte1: UInt8 = 37
    public static let signatureSize: Int = 2
    public static let packetIDSize: Int = 8

    public private(set) var nextPacketID: Int64 = -1
    private var packetBuffer: [UInt8]

    public init(initialCapacity: Int = 4096) {
        self.packetBuffer = []
        self.packetBuffer.reserveCapacity(max(initialCapacity, 64))
    }

    public func reset() {
        nextPacketID = -1
    }

    /// Builds a wire-ready Airwire UDP packet into an internal reusable buffer and passes it to `body`.
    /// Advances `nextPacketID` when `packetPacing` is enabled.
    @discardableResult
    public func buildPacket(
        payload: UnsafeBufferPointer<UInt8>,
        packetPacing: Bool
    ) -> [UInt8] {
        packetBuffer.removeAll(keepingCapacity: true)
        packetBuffer.append(Self.signatureByte0)
        packetBuffer.append(Self.signatureByte1)

        if packetPacing {
            var bigEndianID = nextPacketID.bigEndian
            withUnsafeBytes(of: &bigEndianID) { raw in
                packetBuffer.append(contentsOf: raw)
            }
            nextPacketID &+= 1
            if nextPacketID > Int64.max - 16 {
                nextPacketID = -2
            }
        }

        if let base = payload.baseAddress, payload.count > 0 {
            packetBuffer.append(contentsOf: UnsafeBufferPointer(start: base, count: payload.count))
        }

        return packetBuffer
    }

    /// Convenience overload for `[UInt8]` payloads.
    public func buildPacket(payload: [UInt8], packetPacing: Bool) -> [UInt8] {
        payload.withUnsafeBufferPointer { ptr in
            buildPacket(payload: ptr, packetPacing: packetPacing)
        }
    }
}
