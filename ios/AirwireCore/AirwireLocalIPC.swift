import Foundation
import Darwin
import Security

/// Direct file-based App Group container helper (bypasses `cfprefsd`, which can isolate
/// `UserDefaults(suiteName:)` on TrollStore). Returns `nil` when no App Group container exists
/// (e.g. TrollStore system apps without a provisioned group container, or LiveContainer).
public enum AirwireSharedContainer {
    private static let secretLock = NSLock()
    private static var cachedSecret: String?

    public static var containerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AirwireConstants.appGroupID)
    }

    public static func fileURL(_ filename: String) -> URL? {
        containerURL?.appendingPathComponent(filename)
    }

    public static func readJSON<T: Decodable>(_ type: T.Type, filename: String) -> T? {
        guard let url = fileURL(filename),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    public static func writeJSON<T: Encodable>(_ value: T, filename: String) {
        guard let url = fileURL(filename),
              let data = try? JSONEncoder().encode(value) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    public static func removeFile(_ filename: String) {
        guard let url = fileURL(filename) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Returns a persistent per-install 256-bit hex secret stored in the App Group container
    /// when available, or `nil` when no shared container exists (e.g. TrollStore system app).
    public static func ipcSecret() -> String? {
        secretLock.lock()
        defer { secretLock.unlock() }
        if let existing = cachedSecret {
            return existing
        }
        guard containerURL != nil else { return nil }
        if let stored = readJSON(String.self, filename: "ipc_secret.json"), !stored.isEmpty {
            cachedSecret = stored
            return stored
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        writeJSON(generated, filename: "ipc_secret.json")
        cachedSecret = generated
        return generated
    }
}

public struct AirwireIPCMessage: Codable {
    public enum Kind: String, Codable {
        case getConfig
        case config
        case stats
        case log
        case stop
    }

    public var kind: Kind
    public var token: String?
    public var config: AirwireConfig?
    public var stats: AirwireLiveStats?
    public var log: AirwireLogEntry?

    public init(
        kind: Kind,
        token: String? = nil,
        config: AirwireConfig? = nil,
        stats: AirwireLiveStats? = nil,
        log: AirwireLogEntry? = nil
    ) {
        self.kind = kind
        self.token = token
        self.config = config
        self.stats = stats
        self.log = log
    }
}

public enum AirwireLocalIPCPorts {
    public static let appPort: UInt16 = 49210
    public static let extPort: UInt16 = 49211
}

private let loopbackAddrNetworkOrder = inet_addr("127.0.0.1")

private func makeLoopbackUDPSocket(bindPort: UInt16) -> Int32 {
    let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return -1 }

    var yes: Int32 = 1
    // Use SO_REUSEADDR (not SO_REUSEPORT) so another local process cannot co-bind the same port.
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

    let flags = fcntl(fd, F_GETFL, 0)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = bindPort.bigEndian
    addr.sin_addr = in_addr(s_addr: loopbackAddrNetworkOrder)

    let res = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if res != 0 {
        Darwin.close(fd)
        return -1
    }
    return fd
}

private func sendLoopbackMessage(_ message: AirwireIPCMessage, via fd: Int32, toPort port: UInt16) {
    guard fd >= 0, let data = try? JSONEncoder().encode(message) else { return }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: loopbackAddrNetworkOrder)

    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                _ = Darwin.sendto(fd, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

/// Runs inside the Main App to serve live `AirwireConfig` to `AirwireBroadcastExtension`
/// and receive live `AirwireLiveStats` / `AirwireLogEntry` over `127.0.0.1` UDP.
/// Works even on TrollStore system apps where `containermanagerd` does not create a shared App Group.
public final class AirwireAppIPCServer {
    private let appPort: UInt16
    private let extPort: UInt16
    private let sharedSecret: String?
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.javaarchive.airwire.ipc.app", qos: .utility)

    public var configProvider: (() -> AirwireConfig)?
    public var onStats: ((AirwireLiveStats) -> Void)?
    public var onLog: ((AirwireLogEntry) -> Void)?

    public init(
        appPort: UInt16 = AirwireLocalIPCPorts.appPort,
        extPort: UInt16 = AirwireLocalIPCPorts.extPort,
        sharedSecret: String? = AirwireSharedContainer.ipcSecret()
    ) {
        self.appPort = appPort
        self.extPort = extPort
        self.sharedSecret = sharedSecret
    }

    deinit {
        stop()
    }

    public func start() {
        stop()
        let sock = makeLoopbackUDPSocket(bindPort: appPort)
        guard sock >= 0 else { return }
        self.fd = sock

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncoming()
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        source.resume()
        self.readSource = source
    }

    public func stop() {
        if let source = readSource {
            source.cancel()
            readSource = nil
            fd = -1
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    public func pushLiveConfig(_ config: AirwireConfig) {
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            let msg = AirwireIPCMessage(kind: .config, token: self.sharedSecret, config: config)
            sendLoopbackMessage(msg, via: self.fd, toPort: self.extPort)
        }
    }

    public func sendStop() {
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            let msg = AirwireIPCMessage(kind: .stop, token: self.sharedSecret)
            sendLoopbackMessage(msg, via: self.fd, toPort: self.extPort)
        }
    }

    private func isAuthorized(msg: AirwireIPCMessage, sender: sockaddr_in) -> Bool {
        guard sender.sin_addr.s_addr == loopbackAddrNetworkOrder else { return false }
        if let secret = sharedSecret {
            return msg.token == secret
        }
        // Fallback when no shared App Group exists (TrollStore system app): only accept from extPort.
        return UInt16(bigEndian: sender.sin_port) == extPort
    }

    private func drainIncoming() {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n: ssize_t = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.recvfrom(fd, &buf, buf.count, 0, sa, &senderLen)
                }
            }
            if n <= 0 { break }
            let data = Data(buf[0..<n])
            guard let msg = try? JSONDecoder().decode(AirwireIPCMessage.self, from: data),
                  isAuthorized(msg: msg, sender: senderAddr) else {
                continue
            }
            switch msg.kind {
            case .getConfig:
                if let cfg = configProvider?() {
                    let reply = AirwireIPCMessage(kind: .config, token: sharedSecret, config: cfg)
                    let replyPort = UInt16(bigEndian: senderAddr.sin_port)
                    sendLoopbackMessage(reply, via: fd, toPort: replyPort > 0 ? replyPort : extPort)
                }
            case .stats:
                if let stats = msg.stats {
                    onStats?(stats)
                }
            case .log:
                if let entry = msg.log {
                    onLog?(entry)
                }
            case .config, .stop:
                break
            }
        }
    }
}

/// Runs inside `AirwireBroadcastExtension` to fetch live `AirwireConfig` from the Main App
/// and push `AirwireLiveStats` / `AirwireLogEntry` back over `127.0.0.1` UDP.
public final class AirwireExtensionIPCClient {
    private let appPort: UInt16
    private let extPort: UInt16
    private let sharedSecret: String?
    private var fd: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let queue = DispatchQueue(label: "com.javaarchive.airwire.ipc.ext", qos: .utility)

    public init(
        appPort: UInt16 = AirwireLocalIPCPorts.appPort,
        extPort: UInt16 = AirwireLocalIPCPorts.extPort,
        sharedSecret: String? = AirwireSharedContainer.ipcSecret()
    ) {
        self.appPort = appPort
        self.extPort = extPort
        self.sharedSecret = sharedSecret
    }

    deinit {
        stop()
    }

    private func isAuthorized(msg: AirwireIPCMessage, sender: sockaddr_in) -> Bool {
        guard sender.sin_addr.s_addr == loopbackAddrNetworkOrder,
              UInt16(bigEndian: sender.sin_port) == appPort else {
            return false
        }
        if let secret = sharedSecret {
            return msg.token == secret
        }
        return true
    }

    /// Synchronously requests the latest `AirwireConfig` from the Main App over `127.0.0.1` UDP
    /// before `startListening` is called.
    public func fetchConfigFromApp(timeoutMs: Int = 350) -> AirwireConfig? {
        guard readSource == nil else { return nil }
        if fd < 0 {
            fd = makeLoopbackUDPSocket(bindPort: extPort)
        }
        guard fd >= 0 else { return nil }

        let request = AirwireIPCMessage(kind: .getConfig, token: sharedSecret)
        sendLoopbackMessage(request, via: fd, toPort: appPort)

        let deadline = Date().timeIntervalSince1970 + Double(timeoutMs) / 1000.0
        var retried = false
        var buf = [UInt8](repeating: 0, count: 16384)

        while Date().timeIntervalSince1970 < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 40)
            if ready > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n: ssize_t = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.recvfrom(fd, &buf, buf.count, 0, sa, &senderLen)
                    }
                }
                if n > 0,
                   let msg = try? JSONDecoder().decode(AirwireIPCMessage.self, from: Data(buf[0..<n])),
                   isAuthorized(msg: msg, sender: senderAddr),
                   msg.kind == .config,
                   var cfg = msg.config {
                    cfg.sanitize()
                    return cfg
                }
            } else if !retried && (deadline - Date().timeIntervalSince1970) < Double(timeoutMs) / 2000.0 {
                retried = true
                sendLoopbackMessage(request, via: fd, toPort: appPort)
            }
        }
        return nil
    }

    /// Asynchronously asks the Main App for a fresh `AirwireConfig` while `startListening` is active.
    public func requestConfigRefresh() {
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            let request = AirwireIPCMessage(kind: .getConfig, token: self.sharedSecret)
            sendLoopbackMessage(request, via: self.fd, toPort: self.appPort)
        }
    }

    public func startListening(
        onConfig: @escaping (AirwireConfig) -> Void,
        onStop: @escaping () -> Void
    ) {
        if fd < 0 {
            fd = makeLoopbackUDPSocket(bindPort: extPort)
        }
        guard fd >= 0, readSource == nil else { return }
        let sock = fd

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncoming(onConfig: onConfig, onStop: onStop)
        }
        source.setCancelHandler {
            Darwin.close(sock)
        }
        source.resume()
        self.readSource = source
    }

    public func sendStats(_ stats: AirwireLiveStats) {
        guard fd >= 0 else { return }
        let msg = AirwireIPCMessage(kind: .stats, token: sharedSecret, stats: stats)
        sendLoopbackMessage(msg, via: fd, toPort: appPort)
    }

    public func sendLog(_ entry: AirwireLogEntry) {
        guard fd >= 0 else { return }
        let msg = AirwireIPCMessage(kind: .log, token: sharedSecret, log: entry)
        sendLoopbackMessage(msg, via: fd, toPort: appPort)
    }

    public func stop() {
        if let source = readSource {
            source.cancel()
            readSource = nil
            fd = -1
        } else if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    private func drainIncoming(
        onConfig: @escaping (AirwireConfig) -> Void,
        onStop: @escaping () -> Void
    ) {
        guard fd >= 0 else { return }
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n: ssize_t = withUnsafeMutablePointer(to: &senderAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.recvfrom(fd, &buf, buf.count, 0, sa, &senderLen)
                }
            }
            if n <= 0 { break }
            guard let msg = try? JSONDecoder().decode(AirwireIPCMessage.self, from: Data(buf[0..<n])),
                  isAuthorized(msg: msg, sender: senderAddr) else {
                continue
            }
            switch msg.kind {
            case .config:
                if var cfg = msg.config {
                    cfg.sanitize()
                    onConfig(cfg)
                }
            case .stop:
                onStop()
            case .getConfig, .stats, .log:
                break
            }
        }
    }
}
