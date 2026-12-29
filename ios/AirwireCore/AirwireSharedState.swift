import Foundation

public struct AirwireLiveStats: Codable, Equatable {
    public var isStreaming: Bool
    public var sourceName: String
    public var targetAddress: String
    public var packetsSent: UInt64
    public var bytesSent: UInt64
    public var sendErrors: UInt64
    public var encodeErrors: UInt64
    public var packetsPerSecond: Double
    public var kbps: Double
    public var levelLeft: Float
    public var levelRight: Float
    public var inputFormatDescription: String
    public var lastError: String?
    public var updatedAt: TimeInterval

    public init(
        isStreaming: Bool = false,
        sourceName: String = "",
        targetAddress: String = "",
        packetsSent: UInt64 = 0,
        bytesSent: UInt64 = 0,
        sendErrors: UInt64 = 0,
        encodeErrors: UInt64 = 0,
        packetsPerSecond: Double = 0,
        kbps: Double = 0,
        levelLeft: Float = 0,
        levelRight: Float = 0,
        inputFormatDescription: String = "",
        lastError: String? = nil,
        updatedAt: TimeInterval = 0
    ) {
        self.isStreaming = isStreaming
        self.sourceName = sourceName
        self.targetAddress = targetAddress
        self.packetsSent = packetsSent
        self.bytesSent = bytesSent
        self.sendErrors = sendErrors
        self.encodeErrors = encodeErrors
        self.packetsPerSecond = packetsPerSecond
        self.kbps = kbps
        self.levelLeft = levelLeft
        self.levelRight = levelRight
        self.inputFormatDescription = inputFormatDescription
        self.lastError = lastError
        self.updatedAt = updatedAt
    }

    /// True if stats indicate an active stream updated within the last 3 seconds.
    public var isFreshlyActive: Bool {
        isStreaming && (Date().timeIntervalSince1970 - updatedAt) < 3.0
    }

    public static func load(from defaults: UserDefaults = AirwireConstants.sharedDefaults) -> AirwireLiveStats {
        if let fileStats = AirwireSharedContainer.readJSON(AirwireLiveStats.self, filename: "stats.json") {
            return fileStats
        }
        guard let data = defaults.data(forKey: AirwireConstants.statsDefaultsKey),
              let decoded = try? JSONDecoder().decode(AirwireLiveStats.self, from: data) else {
            return AirwireLiveStats()
        }
        return decoded
    }

    public func save(to defaults: UserDefaults = AirwireConstants.sharedDefaults) {
        AirwireSharedContainer.writeJSON(self, filename: "stats.json")
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: AirwireConstants.statsDefaultsKey)
        }
    }
}

public struct AirwireLogEntry: Codable, Identifiable, Equatable {
    public enum Level: String, Codable {
        case info
        case warn
        case error
    }

    public var id: UUID
    public var timestamp: TimeInterval
    public var level: Level
    public var message: String

    public init(id: UUID = UUID(), timestamp: TimeInterval = Date().timeIntervalSince1970, level: Level, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}

public final class AirwireSharedLogger {
    public static let shared = AirwireSharedLogger()
    private let lock = NSLock()
    private let maxEntries = 200
    public var onLogEntry: ((AirwireLogEntry) -> Void)?

    private init() {}

    public func log(_ level: AirwireLogEntry.Level, _ message: String) {
        let entry = AirwireLogEntry(level: level, message: message)
        append(entry, forward: true)
    }

    public func appendRemote(_ entry: AirwireLogEntry) {
        append(entry, forward: false)
    }

    private func append(_ entry: AirwireLogEntry, forward: Bool) {
        lock.lock()
        let defaults = AirwireConstants.sharedDefaults
        var entries = loadUnlocked(from: defaults)
        if !entries.contains(where: { $0.id == entry.id }) {
            entries.append(entry)
            if entries.count > maxEntries {
                entries.removeFirst(entries.count - maxEntries)
            }
            AirwireSharedContainer.writeJSON(entries, filename: "logs.json")
            if let data = try? JSONEncoder().encode(entries) {
                defaults.set(data, forKey: AirwireConstants.logsDefaultsKey)
            }
        }
        let callback = forward ? onLogEntry : nil
        lock.unlock()
        callback?(entry)
    }

    public func load() -> [AirwireLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked(from: AirwireConstants.sharedDefaults)
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        AirwireSharedContainer.removeFile("logs.json")
        AirwireConstants.sharedDefaults.removeObject(forKey: AirwireConstants.logsDefaultsKey)
    }

    private func loadUnlocked(from defaults: UserDefaults) -> [AirwireLogEntry] {
        if let fileEntries = AirwireSharedContainer.readJSON([AirwireLogEntry].self, filename: "logs.json") {
            return fileEntries
        }
        guard let data = defaults.data(forKey: AirwireConstants.logsDefaultsKey),
              let entries = try? JSONDecoder().decode([AirwireLogEntry].self, from: data) else {
            return []
        }
        return entries
    }
}

public final class AirwireDarwinNotifier {
    public static func post(name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }

    private var callbacks: [String: () -> Void] = [:]

    public init() {}

    public func observe(name: String, callback: @escaping () -> Void) {
        callbacks[name] = callback
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            center,
            observer,
            { _, observer, cfName, _, _ in
                guard let observer = observer, let cfName = cfName else { return }
                let notifier = Unmanaged<AirwireDarwinNotifier>.fromOpaque(observer).takeUnretainedValue()
                let key = cfName.rawValue as String
                notifier.callbacks[key]?()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
    }

    public func removeAll() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterRemoveEveryObserver(center, observer)
        callbacks.removeAll()
    }

    deinit {
        removeAll()
    }
}
