import Foundation
@testable import Pulsepond

let testWriteKey = "ppw_v1_0123456789abcdef0123456789abcdef_0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

final class TestClock: PulsepondClock, @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64

    init(_ value: Int64 = 1_700_000_000_000) {
        self.value = value
    }

    func nowMilliseconds() -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(by milliseconds: Int64) {
        lock.lock()
        value += milliseconds
        lock.unlock()
    }
}

final class TestUUIDGenerator: UUIDGenerating, @unchecked Sendable {
    private let lock = NSLock()
    private var counter = 0

    func v4() -> String {
        next(version: "4")
    }

    func v7(timestampMilliseconds: Int64) -> String {
        next(version: "7")
    }

    private func next(version: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        counter += 1
        return String(format: "00000000-0000-%@000-8000-%012d", version, counter)
    }
}

struct ZeroJitter: RetryJitter {
    func delayMilliseconds(attempt: Int) -> Int { 30_000 }
}

actor TestTransport: PulsepondTransport {
    private var results: [TransportResult]
    private(set) var requests: [(writeKey: String, body: Data)] = []

    init(_ results: [TransportResult] = [.response(status: 202, retryAfter: nil)]) {
        self.results = results
    }

    func post(writeKey: String, body: Data) -> TransportResult {
        requests.append((writeKey, body))
        return results.isEmpty ? .response(status: 202, retryAfter: nil) : results.removeFirst()
    }

    func requestCount() -> Int { requests.count }

    func bodies() -> [String] {
        requests.compactMap { String(data: $0.body, encoding: .utf8) }
    }
}

func makeConfig(
    batchSize: Int = 20,
    flushIntervalMilliseconds: Int = 0,
    maxQueueSize: Int = 1_000,
    eventTTLMilliseconds: Int64 = 23 * 60 * 60 * 1_000,
    persistence: PulsepondIdentityPersistence = .memory,
    onDiagnostic: (@Sendable (PulsepondDiagnostic) -> Void)? = nil
) throws -> ResolvedConfig {
    try resolveConfig(
        PulsepondConfig(
            endpoint: URL(string: "https://events.example.com/v1/batch")!,
            writeKey: testWriteKey,
            environment: "test",
            appVersion: "1.2.3",
            release: "ios@1.2.3",
            persistence: persistence,
            batchSize: batchSize,
            flushIntervalMilliseconds: flushIntervalMilliseconds,
            maxQueueSize: maxQueueSize,
            eventTTLMilliseconds: eventTTLMilliseconds,
            onDiagnostic: onDiagnostic
        )
    )
}

func makeClient(
    config: ResolvedConfig? = nil,
    clock: TestClock = TestClock(),
    transport: TestTransport = TestTransport(),
    baseDirectory: URL? = nil
) async throws -> (PulsepondClient, TestTransport, TestClock) {
    let runtime = PulsepondRuntime(
        clock: clock,
        transport: transport,
        uuid: TestUUIDGenerator(),
        jitter: ZeroJitter()
    )
    let client = try await PulsepondClient.make(
        config: config ?? makeConfig(),
        runtime: runtime,
        baseDirectory: baseDirectory
    )
    return (client, transport, clock)
}
