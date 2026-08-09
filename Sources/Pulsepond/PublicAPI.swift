import Foundation

public enum PulsepondValue: Sendable, Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case string(String)
}

public typealias PulsepondProperties = [String: PulsepondValue]

public enum PulsepondIdentityPersistence: Sendable, Equatable {
    case memory
    case deviceStorage(namespace: String)
}

public struct PulsepondConfig: Sendable {
    public let endpoint: URL
    public let writeKey: String
    public let environment: String
    public let appVersion: String?
    public let release: String?
    public let persistence: PulsepondIdentityPersistence
    public let batchSize: Int
    public let flushIntervalMilliseconds: Int
    public let maxQueueSize: Int
    public let eventTTLMilliseconds: Int64
    public let onDiagnostic: (@Sendable (PulsepondDiagnostic) -> Void)?

    public init(
        endpoint: URL,
        writeKey: String,
        environment: String,
        appVersion: String? = nil,
        release: String? = nil,
        persistence: PulsepondIdentityPersistence = .memory,
        batchSize: Int = 20,
        flushIntervalMilliseconds: Int = 5_000,
        maxQueueSize: Int = 1_000,
        eventTTLMilliseconds: Int64 = 23 * 60 * 60 * 1_000,
        onDiagnostic: (@Sendable (PulsepondDiagnostic) -> Void)? = nil
    ) {
        self.endpoint = endpoint
        self.writeKey = writeKey
        self.environment = environment
        self.appVersion = appVersion
        self.release = release
        self.persistence = persistence
        self.batchSize = batchSize
        self.flushIntervalMilliseconds = flushIntervalMilliseconds
        self.maxQueueSize = maxQueueSize
        self.eventTTLMilliseconds = eventTTLMilliseconds
        self.onDiagnostic = onDiagnostic
    }
}

public enum PulsepondDiagnosticCode: String, Sendable {
    case batchRejected = "batch_rejected"
    case deliveryFailed = "delivery_failed"
    case queueFull = "queue_full"
    case retryExhausted = "retry_exhausted"
    case staleEvent = "stale_event"
    case storageUnavailable = "storage_unavailable"
}

public struct PulsepondDiagnostic: Sendable, Equatable {
    public let code: PulsepondDiagnosticCode
    public let droppedEvents: Int
    public let retryable: Bool
    public let status: Int?

    public init(
        code: PulsepondDiagnosticCode,
        droppedEvents: Int,
        retryable: Bool,
        status: Int? = nil
    ) {
        self.code = code
        self.droppedEvents = droppedEvents
        self.retryable = retryable
        self.status = status
    }
}

public struct PulsepondConfigurationError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public struct PulsepondValidationError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}
