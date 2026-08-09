import Foundation

private let sessionTimeoutMilliseconds: Int64 = 30 * 60 * 1_000
private let maximumUUIDv7Timestamp: Int64 = 0xffffffffffff
private let canonicalAnonymousID = try! NSRegularExpression(
    pattern: "^[0-9a-f]{8}-[0-9a-f]{4}-[47][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
)

internal struct Identity: Sendable, Equatable {
    let installationID: String
    let sessionID: String
}

internal struct StoredIdentity: Codable, Sendable, Equatable {
    let installationID: String?
    let sessionID: String?
    let sessionActivityMilliseconds: Int64?
}

internal protocol IdentityStorage: AnyObject, Sendable {
    func read() throws -> StoredIdentity
    func write(_ value: StoredIdentity) throws
}

internal final class MemoryIdentityStorage: IdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value = StoredIdentity(
        installationID: nil,
        sessionID: nil,
        sessionActivityMilliseconds: nil
    )

    func read() -> StoredIdentity {
        lock.pulsepondWithLock { value }
    }

    func write(_ value: StoredIdentity) {
        lock.pulsepondWithLock { self.value = value }
    }
}

internal final class DeviceIdentityStorage: IdentityStorage, @unchecked Sendable {
    private let fileURL: URL

    init(namespace: String, baseDirectory: URL? = nil) throws {
        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else if let applicationSupport = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first {
            root = applicationSupport.appendingPathComponent("Pulsepond", isDirectory: true)
        } else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableRoot = root
        try mutableRoot.setResourceValues(values)
        fileURL = root.appendingPathComponent("\(namespace).identity.json", isDirectory: false)
    }

    func read() throws -> StoredIdentity {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return StoredIdentity(
                installationID: nil,
                sessionID: nil,
                sessionActivityMilliseconds: nil
            )
        }
        return try JSONDecoder().decode(StoredIdentity.self, from: Data(contentsOf: fileURL))
    }

    func write(_ value: StoredIdentity) throws {
        let data = try JSONEncoder().encode(value)
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}

internal final class ResilientIdentityStorage: IdentityStorage, @unchecked Sendable {
    private let primary: IdentityStorage
    private let fallback = MemoryIdentityStorage()
    private let onUnavailable: @Sendable () -> Void
    private let lock = NSLock()
    private var usingFallback = false
    private var reported = false

    init(primary: IdentityStorage, onUnavailable: @escaping @Sendable () -> Void) {
        self.primary = primary
        self.onUnavailable = onUnavailable
    }

    func read() -> StoredIdentity {
        execute { try $0.read() }
    }

    func write(_ value: StoredIdentity) {
        _ = execute {
            try $0.write(value)
            return value
        }
    }

    private func execute<T>(_ operation: (IdentityStorage) throws -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        let active = usingFallback ? fallback : primary
        do {
            return try operation(active)
        } catch {
            usingFallback = true
            if !reported {
                reported = true
                onUnavailable()
            }
            return try! operation(fallback)
        }
    }
}

internal final class IdentityPersistenceWriter: @unchecked Sendable {
    private let storage: IdentityStorage
    private let beforeDrainEnqueue: (@Sendable () -> Void)?
    private let queue = DispatchQueue(label: "dev.pulsepond.identity", qos: .utility)
    private let lock = NSLock()
    private var pending: StoredIdentity?
    private var scheduled = false
    private var closed = false

    init(
        storage: IdentityStorage,
        beforeDrainEnqueue: (@Sendable () -> Void)? = nil
    ) {
        self.storage = storage
        self.beforeDrainEnqueue = beforeDrainEnqueue
    }

    func submit(_ value: StoredIdentity) {
        let shouldSchedule = lock.pulsepondWithLock { () -> Bool in
            guard !closed else { return false }
            pending = value
            if scheduled { return false }
            scheduled = true
            return true
        }
        if shouldSchedule {
            beforeDrainEnqueue?()
            queue.async { [weak self] in self?.drain() }
        }
    }

    func close() async {
        lock.pulsepondWithLock { closed = true }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                // A submit may have published `pending` immediately before close but
                // not yet enqueued its drain block. The close barrier must perform
                // that drain itself before it can report durable completion.
                drain()
                continuation.resume()
            }
        }
    }

    private func drain() {
        while true {
            let value = lock.pulsepondWithLock { () -> StoredIdentity? in
                guard let value = pending else {
                    scheduled = false
                    return nil
                }
                pending = nil
                return value
            }
            guard let value else { return }
            try? storage.write(value)
        }
    }
}

internal struct IdentityManager: Sendable {
    private(set) var stored: StoredIdentity
    private let uuid: UUIDGenerating
    private let writer: IdentityPersistenceWriter

    init(initial: StoredIdentity, uuid: UUIDGenerating, writer: IdentityPersistenceWriter) {
        self.stored = initial
        self.uuid = uuid
        self.writer = writer
    }

    mutating func current(nowMilliseconds: Int64) -> Identity {
        let installationID = stored.installationID.flatMap {
            isCanonicalAnonymousID($0) ? $0 : nil
        } ?? uuid.v4()
        let reusableSession = stored.sessionID.flatMap {
            isCanonicalAnonymousID($0) ? $0 : nil
        }
        let activity = stored.sessionActivityMilliseconds
        let sessionID: String
        if let reusableSession,
           let activity,
           nowMilliseconds >= activity,
           nowMilliseconds - activity <= sessionTimeoutMilliseconds {
            sessionID = reusableSession
        } else {
            sessionID = uuid.v4()
        }
        stored = StoredIdentity(
            installationID: installationID,
            sessionID: sessionID,
            sessionActivityMilliseconds: nowMilliseconds
        )
        writer.submit(stored)
        return Identity(installationID: installationID, sessionID: sessionID)
    }

    mutating func reset(nowMilliseconds: Int64) {
        stored = StoredIdentity(
            installationID: uuid.v4(),
            sessionID: uuid.v4(),
            sessionActivityMilliseconds: nowMilliseconds
        )
        writer.submit(stored)
    }

    func close() async {
        await writer.close()
    }
}

internal protocol UUIDGenerating: Sendable {
    func v4() -> String
    func v7(timestampMilliseconds: Int64) throws -> String
}

internal struct SecureUUIDGenerator: UUIDGenerating {
    func v4() -> String {
        UUID().uuidString.lowercased()
    }

    func v7(timestampMilliseconds: Int64) throws -> String {
        guard (0...maximumUUIDv7Timestamp).contains(timestampMilliseconds) else {
            throw PulsepondConfigurationError("Pulsepond received an invalid system clock value")
        }
        var generator = SystemRandomNumberGenerator()
        var bytes = (0..<16).map { _ in UInt8.random(in: 0...255, using: &generator) }
        var remaining = UInt64(timestampMilliseconds)
        for index in stride(from: 5, through: 0, by: -1) {
            bytes[index] = UInt8(remaining & 0xff)
            remaining >>= 8
        }
        bytes[6] = (bytes[6] & 0x0f) | 0x70
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        return [
            String(hex.prefix(8)),
            String(hex.dropFirst(8).prefix(4)),
            String(hex.dropFirst(12).prefix(4)),
            String(hex.dropFirst(16).prefix(4)),
            String(hex.dropFirst(20)),
        ].joined(separator: "-")
    }
}

internal func isCanonicalAnonymousID(_ value: String) -> Bool {
    let range = NSRange(value.startIndex..<value.endIndex, in: value)
    return canonicalAnonymousID.firstMatch(in: value, range: range)?.range == range
}

private extension NSLock {
    func pulsepondWithLock<T>(_ operation: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try operation()
    }
}
