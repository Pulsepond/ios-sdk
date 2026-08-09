import Foundation

internal let maxBatchEvents = 100
internal let maxBatchBytes = 60_000
internal let maxQueueBytes = 1_000_000
private let maxProperties = 32
private let maxPropertiesBytes = 20_000
private let maxSafeInteger = 9_007_199_254_740_991
private let slugPattern = try! NSRegularExpression(pattern: "^[A-Za-z0-9][A-Za-z0-9_.-]*$")
private let writeKeyPattern = try! NSRegularExpression(pattern: "^ppw_v1_[0-9a-f]{32}_[0-9a-f]{64}$")

internal struct ResolvedConfig: Sendable {
    let endpoint: URL
    let writeKey: String
    let environment: String
    let appVersion: String?
    let release: String?
    let persistence: PulsepondIdentityPersistence
    let batchSize: Int
    let flushIntervalMilliseconds: Int
    let maxQueueSize: Int
    let eventTTLMilliseconds: Int64
    let onDiagnostic: (@Sendable (PulsepondDiagnostic) -> Void)?
}

internal struct EventEnvelope: Sendable {
    let eventID: String
    let serialized: String
}

internal func resolveConfig(_ config: PulsepondConfig) throws -> ResolvedConfig {
    try validateEndpoint(config.endpoint)
    guard matches(writeKeyPattern, config.writeKey) else {
        throw PulsepondConfigurationError("writeKey must be a canonical Pulsepond publishable key")
    }
    do {
        try validateSlug(field: "environment", value: config.environment, maximum: 32)
        try validateOptionalText(field: "appVersion", value: config.appVersion, maximum: 64)
        try validateOptionalText(field: "release", value: config.release, maximum: 128)
        if case let .deviceStorage(namespace) = config.persistence {
            try validateSlug(field: "persistence namespace", value: namespace, maximum: 64)
        }
    } catch let error as PulsepondValidationError {
        throw PulsepondConfigurationError(error.message)
    }
    guard (1...maxBatchEvents).contains(config.batchSize) else {
        throw PulsepondConfigurationError("batchSize must be from 1 through 100")
    }
    guard (0...3_600_000).contains(config.flushIntervalMilliseconds) else {
        throw PulsepondConfigurationError(
            "flushIntervalMilliseconds must be from 0 through 3600000"
        )
    }
    guard (config.batchSize...10_000).contains(config.maxQueueSize) else {
        throw PulsepondConfigurationError("maxQueueSize must be from batchSize through 10000")
    }
    guard (60_000...604_800_000).contains(config.eventTTLMilliseconds) else {
        throw PulsepondConfigurationError(
            "eventTTLMilliseconds must be from 60000 through 604800000"
        )
    }
    return ResolvedConfig(
        endpoint: config.endpoint,
        writeKey: config.writeKey,
        environment: config.environment,
        appVersion: config.appVersion,
        release: config.release,
        persistence: config.persistence,
        batchSize: config.batchSize,
        flushIntervalMilliseconds: config.flushIntervalMilliseconds,
        maxQueueSize: config.maxQueueSize,
        eventTTLMilliseconds: config.eventTTLMilliseconds,
        onDiagnostic: config.onDiagnostic
    )
}

internal func createEvent(
    config: ResolvedConfig,
    eventID: String,
    eventName: String,
    occurredAtMilliseconds: Int64,
    identity: Identity,
    properties: PulsepondProperties
) throws -> EventEnvelope {
    try validateSlug(field: "eventName", value: eventName, maximum: 64)
    guard occurredAtMilliseconds >= 0 else {
        throw PulsepondConfigurationError("Pulsepond received an invalid system clock value")
    }
    let serializedProperties = try serializeProperties(properties)
    var fields: [String] = []
    fields.append(jsonField("anonymous_installation_id", identity.installationID))
    if let appVersion = config.appVersion {
        fields.append(jsonField("app_version", appVersion))
    }
    fields.append(jsonField("environment", config.environment))
    fields.append(jsonField("event_id", eventID))
    fields.append(jsonField("event_name", eventName))
    fields.append(jsonField("occurred_at", formatTimestamp(occurredAtMilliseconds)))
    fields.append(jsonField("platform", "ios"))
    fields.append("\"properties\":\(serializedProperties)")
    if let release = config.release {
        fields.append(jsonField("release", release))
    }
    fields.append("\"schema_version\":1")
    fields.append(jsonField("session_id", identity.sessionID))
    return EventEnvelope(eventID: eventID, serialized: "{\(fields.joined(separator: ","))}")
}

private func serializeProperties(_ properties: PulsepondProperties) throws -> String {
    guard properties.count <= maxProperties else {
        throw PulsepondValidationError("properties must contain at most 32 values")
    }
    let entries = try properties.keys.sorted().map { name in
        try validateSlug(field: "property name", value: name, maximum: 64)
        guard let value = properties[name] else {
            throw PulsepondValidationError("property value is unavailable")
        }
        let serializedValue: String
        switch value {
        case .null:
            serializedValue = "null"
        case let .bool(value):
            serializedValue = value ? "true" : "false"
        case let .integer(value):
            guard (-maxSafeInteger...maxSafeInteger).contains(value) else {
                throw PulsepondValidationError(
                    "numeric properties must be JavaScript-safe integers"
                )
            }
            serializedValue = String(value)
        case let .string(value):
            guard isPrintableText(value, maximum: 256) else {
                throw PulsepondValidationError(
                    "string properties must be trimmed printable ASCII within 256 characters"
                )
            }
            serializedValue = jsonString(value)
        }
        return "\(jsonString(name)):\(serializedValue)"
    }
    let serialized = "{\(entries.joined(separator: ","))}"
    guard serialized.utf8.count <= maxPropertiesBytes else {
        throw PulsepondValidationError("properties must serialize within 20000 bytes")
    }
    return serialized
}

private func validateEndpoint(_ endpoint: URL) throws {
    guard let components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
          let scheme = components.scheme?.lowercased(),
          let host = components.host?.lowercased() else {
        throw PulsepondConfigurationError("endpoint must be an absolute URL")
    }
    let local = host == "localhost" || host == "127.0.0.1" || host == "::1"
    guard scheme == "https" || (scheme == "http" && local) else {
        throw PulsepondConfigurationError("endpoint must use HTTPS, or HTTP on localhost")
    }
    guard components.user == nil,
          components.password == nil,
          components.query == nil,
          components.fragment == nil,
          components.path == "/v1/batch" else {
        throw PulsepondConfigurationError(
            "endpoint must be an origin followed by the exact /v1/batch path"
        )
    }
}

internal func validateSlug(field: String, value: String, maximum: Int) throws {
    guard !value.isEmpty,
          value.utf8.count <= maximum,
          value.unicodeScalars.allSatisfy({ $0.isASCII }),
          matches(slugPattern, value) else {
        throw PulsepondValidationError(
            "\(field) must be an ASCII slug within \(maximum) characters"
        )
    }
}

private func validateOptionalText(field: String, value: String?, maximum: Int) throws {
    if let value, !isPrintableText(value, maximum: maximum) {
        throw PulsepondValidationError(
            "\(field) must be trimmed printable ASCII within \(maximum) characters"
        )
    }
}

private func isPrintableText(_ value: String, maximum: Int) -> Bool {
    let bytes = Array(value.utf8)
    return !bytes.isEmpty && bytes.count <= maximum
        && (0x21...0x7e).contains(bytes[0])
        && (0x21...0x7e).contains(bytes[bytes.count - 1])
        && bytes.allSatisfy { (0x20...0x7e).contains($0) }
}

private func matches(_ expression: NSRegularExpression, _ value: String) -> Bool {
    let range = NSRange(value.startIndex..<value.endIndex, in: value)
    return expression.firstMatch(in: value, range: range)?.range == range
}

private func jsonField(_ name: String, _ value: String) -> String {
    "\(jsonString(name)):\(jsonString(value))"
}

private func jsonString(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22: result += "\\\""
        case 0x5c: result += "\\\\"
        case 0x08: result += "\\b"
        case 0x0c: result += "\\f"
        case 0x0a: result += "\\n"
        case 0x0d: result += "\\r"
        case 0x09: result += "\\t"
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}

private func formatTimestamp(_ milliseconds: Int64) -> String {
    let seconds = milliseconds / 1_000
    let remainder = milliseconds % 1_000
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .iso8601)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return "\(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))).\(String(format: "%03lld", remainder))Z"
}
