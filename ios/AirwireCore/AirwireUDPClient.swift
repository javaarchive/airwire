import Foundation
import Darwin

public enum AirwireUDPError: Error, LocalizedError {
    case invalidAddress(String)
    case resolutionFailed(host: String, port: Int, reason: String)
    case socketCreationFailed(Int32)
    case connectFailed(Int32)
    case sendFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress(let msg):
            return "Invalid address: \(msg)"
        case .resolutionFailed(let host, let port, let reason):
            return "Cannot resolve \(host):\(port): \(reason)"
        case .socketCreationFailed(let code):
            return "UDP socket creation failed: \(String(cString: strerror(code))) (\(code))"
        case .connectFailed(let code):
            return "UDP connect failed: \(String(cString: strerror(code))) (\(code))"
        case .sendFailed(let code):
            return "UDP send failed: \(String(cString: strerror(code))) (\(code))"
        }
    }
}

/// Low-overhead POSIX BSD UDP client designed for high-frequency audio streaming
/// inside both the main app and the 50 MB-capped ReplayKit Broadcast Extension.
public final class AirwireUDPClient {
    private var fd: Int32 = -1
    private let lock = NSLock()
    public private(set) var resolvedTargetDescription: String = ""

    public init() {}

    deinit {
        close()
    }

    public func connect(host: String, port: Int, wifiQoSVoicePriority: Bool = true) throws {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw AirwireUDPError.invalidAddress("Host is empty")
        }
        guard (1...65535).contains(port) else {
            throw AirwireUDPError.invalidAddress("Port \(port) out of range")
        }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = IPPROTO_UDP

        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(trimmedHost, String(port), &hints, &result)
        guard status == 0, let addrList = result else {
            let reason = String(cString: gai_strerror(status))
            throw AirwireUDPError.resolutionFailed(host: trimmedHost, port: port, reason: reason)
        }
        defer { freeaddrinfo(addrList) }

        var lastErrno: Int32 = 0
        var chosenFD: Int32 = -1
        var current: UnsafeMutablePointer<addrinfo>? = addrList

        while let info = current {
            let sock = Darwin.socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if sock >= 0 {
                // Prevent SIGPIPE
                var noSigPipe: Int32 = 1
                setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

                // Non-blocking so real-time audio threads never stall
                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                // Request low-latency Wi-Fi WMM Voice priority when enabled
                if wifiQoSVoicePriority {
                    var serviceType = NET_SERVICE_TYPE_VO
                    _ = setsockopt(sock, SOL_SOCKET, SO_NET_SERVICE_TYPE, &serviceType, socklen_t(MemoryLayout<Int32>.size))
                }

                // Generous send buffer for bursty repeat_packets
                var sndBuf: Int32 = 262_144
                _ = setsockopt(sock, SOL_SOCKET, SO_SNDBUF, &sndBuf, socklen_t(MemoryLayout<Int32>.size))

                if Darwin.connect(sock, info.pointee.ai_addr, info.pointee.ai_addrlen) == 0 {
                    chosenFD = sock
                    break
                } else {
                    lastErrno = errno
                    Darwin.close(sock)
                }
            } else {
                lastErrno = errno
            }
            current = info.pointee.ai_next
        }

        guard chosenFD >= 0 else {
            throw AirwireUDPError.connectFailed(lastErrno)
        }

        lock.lock()
        if fd >= 0 {
            Darwin.close(fd)
        }
        fd = chosenFD
        resolvedTargetDescription = "\(trimmedHost):\(port)"
        lock.unlock()
    }

    @discardableResult
    public func send(_ data: [UInt8]) throws -> Int {
        lock.lock()
        let sock = fd
        lock.unlock()
        guard sock >= 0 else {
            throw AirwireUDPError.sendFailed(ENOTCONN)
        }

        let sent: ssize_t = data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return 0 }
            return Darwin.send(sock, base, rawBuf.count, 0)
        }
        if sent < 0 {
            throw AirwireUDPError.sendFailed(errno)
        }
        return Int(sent)
    }

    public func close() {
        lock.lock()
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        lock.unlock()
    }
}
