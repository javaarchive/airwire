import Foundation
import Darwin
import Security
import CryptoKit

/// Direct file-based App Group container helper (bypasses `cfprefsd`, which can isolate
/// `UserDefaults(suiteName:)` on TrollStore). Returns `nil` when no App Group container exists
/// (e.g. TrollStore system apps without a provisioned group container, or LiveContainer).
public enum AirwireSharedContainer {
    private static let secretLock = NSLock()
    private static var cachedSecret: String?

    public static var resolvedAppGroupID: String {
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AirwireConstants.appGroupID) != nil {
            return AirwireConstants.appGroupID
        }
        if AirwireConstants.appGroupID != AirwireConstants.legacyAppGroupID,
           FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AirwireConstants.legacyAppGroupID) != nil {
            return AirwireConstants.legacyAppGroupID
        }
        return AirwireConstants.appGroupID
    }

    public static var containerURL: URL? {
        if let dynamicURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AirwireConstants.appGroupID) {
            return dynamicURL
        }
        if AirwireConstants.appGroupID != AirwireConstants.legacyAppGroupID {
            return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AirwireConstants.legacyAppGroupID)
        }
        return nil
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
    /// Uses `O_CREAT | O_EXCL` so concurrent first-launch reads between app and extension
    /// always converge on the same secret.
    public static func ipcSecret() -> String? {
        secretLock.lock()
        defer { secretLock.unlock() }
        if let existing = cachedSecret {
            return existing
        }
        guard let url = fileURL("ipc_secret.json") else { return nil }
        if let stored = readJSON(String.self, filename: "ipc_secret.json"), !stored.isEmpty {
            cachedSecret = stored
            return stored
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let generated = bytes.map { String(format: "%02x", $0) }.joined()
        guard let encoded = try? JSONEncoder().encode(generated) else { return nil }

        // Atomically create only if the file does not already exist.
        let tmpURL = url.deletingLastPathComponent().appendingPathComponent("ipc_secret.\(UUID().uuidString).tmp")
        do {
            try encoded.write(to: tmpURL, options: .atomic)
            let linked = tmpURL.withUnsafeFileSystemRepresentation { src in
                url.withUnsafeFileSystemRepresentation { dst in
                    guard let s = src, let d = dst else { return Int32(-1) }
                    return Darwin.link(s, d)
                }
            }
            try? FileManager.default.removeItem(at: tmpURL)
            if linked == 0 {
                cachedSecret = generated
                return generated
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
        }

        // Another process won the race; read its committed secret.
        if let winner = readJSON(String.self, filename: "ipc_secret.json"), !winner.isEmpty {
            cachedSecret = winner
            return winner
        }
        return nil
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
    public var nonce: String?
    public var mac: String?
    public var config: AirwireConfig?
    public var stats: AirwireLiveStats?
    public var log: AirwireLogEntry?

    public init(
        kind: Kind,
        nonce: String? = nil,
        mac: String? = nil,
        config: AirwireConfig? = nil,
        stats: AirwireLiveStats? = nil,
        log: AirwireLogEntry? = nil
    ) {
        self.kind = kind
        self.nonce = nonce
        self.mac = mac
        self.config = config
        self.stats = stats
        self.log = log
    }

    private func canonicalPayloadForMAC() -> Data? {
        var unsigned = self
        unsigned.mac = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(unsigned)
    }

    public func computeMAC(secret: String) -> String? {
        guard let payload = canonicalPayloadForMAC() else { return nil }
        let key = SymmetricKey(data: Data(secret.utf8))
        let code = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        return code.map { String(format: "%02x", $0) }.joined()
    }

    public mutating func sign(with secret: String?) {
        guard let secret = secret else { return }
        self.nonce = UUID().uuidString
        self.mac = computeMAC(secret: secret)
    }

    public func verify(with secret: String) -> Bool {
        guard let n = nonce, let m = mac, !n.isEmpty, !m.isEmpty,
              let expected = computeMAC(secret: secret) else {
            return false
        }
        return m == expected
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
    private var pendingRestart = false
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
        if let source = readSource {
            source.cancel()
        } else if fd >= 0 {
            Darwin.close(fd)
        }
    }

    public func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if let existing = self.readSource {
                self.pendingRestart = true
                self.readSource = nil
                self.fd = -1
                existing.cancel()
            } else {
                if self.fd >= 0 {
                    Darwin.close(self.fd)
                    self.fd = -1
                }
                self.bindAndStartLocked()
            }
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRestart = false
            if let source = self.readSource {
                self.readSource = nil
                self.fd = -1
                source.cancel()
            } else if self.fd >= 0 {
                Darwin.close(self.fd)
                self.fd = -1
            }
        }
    }

    private func bindAndStartLocked() {
        let sock = makeLoopbackUDPSocket(bindPort: appPort)
        guard sock >= 0 else { return }
        self.fd = sock

        let source = DispatchSource.makeReadSource(fileDescriptor: sock, queue: queue)
        source.setEventHandler { [weak self] in
            self?.drainIncoming()
        }
        source.setCancelHandler { [weak self] in
            Darwin.close(sock)
            guard let self = self, self.pendingRestart else { return }
            self.pendingRestart = false
            self.bindAndStartLocked()
        }
        source.resume()
        self.readSource = source
    }

    public func pushLiveConfig(_ config: AirwireConfig) {
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            var msg = AirwireIPCMessage(kind: .config, config: config)
            msg.sign(with: self.sharedSecret)
            sendLoopbackMessage(msg, via: self.fd, toPort: self.extPort)
        }
    }

    public func sendStop() {
        queue.async { [weak self] in
            guard let self = self, self.fd >= 0 else { return }
            var msg = AirwireIPCMessage(kind: .stop)
            msg.sign(with: self.sharedSecret)
            sendLoopbackMessage(msg, via: self.fd, toPort: self.extPort)
        }
    }

    private func isAuthorized(msg: AirwireIPCMessage, sender: sockaddr_in) -> Bool {
        guard sender.sin_addr.s_addr == loopbackAddrNetworkOrder else { return false }
        if let secret = sharedSecret {
            return msg.verify(with: secret)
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
                    var reply = AirwireIPCMessage(kind: .config, config: cfg)
                    reply.sign(with: sharedSecret)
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
            return msg.verify(with: secret)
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

        var request = AirwireIPCMessage(kind: .getConfig)
        request.sign(with: sharedSecret)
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
            var request = AirwireIPCMessage(kind: .getConfig)
            request.sign(with: self.sharedSecret)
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
        var msg = AirwireIPCMessage(kind: .stats, stats: stats)
        msg.sign(with: sharedSecret)
        sendLoopbackMessage(msg, via: fd, toPort: appPort)
    }

    public func sendLog(_ entry: AirwireLogEntry) {
        guard fd >= 0 else { return }
        var msg = AirwireIPCMessage(kind: .log, log: entry)
        msg.sign(with: sharedSecret)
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
