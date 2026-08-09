import Foundation
import XCTest
@testable import Pulsepond

final class ClientTests: XCTestCase {
    func testTracksAndFlushesAValidBatch() async throws {
        let (client, transport, _) = try await makeClient()
        let eventID = try await client.track("app_open", properties: ["source": .string("test")])
        await client.flush()
        XCTAssertEqual(eventID, "00000000-0000-7000-8000-000000000003")
        let requestCount = await transport.requestCount()
        let bodies = await transport.bodies()
        XCTAssertEqual(requestCount, 1)
        let body = try XCTUnwrap(bodies.first)
        XCTAssertTrue(body.contains("\"event_name\":\"app_open\""))
        await client.shutdown()
    }

    func testQueueBoundDropsWithoutSendingPayloadToDiagnostic() async throws {
        let diagnostics = LockedDiagnostics()
        let config = try makeConfig(batchSize: 1, maxQueueSize: 1) {
            diagnostics.append($0)
        }
        let transport = TestTransport([.response(status: 500, retryAfter: nil)])
        let (client, _, _) = try await makeClient(config: config, transport: transport)
        _ = try await client.track("first")
        let dropped = try await client.track("second")
        XCTAssertNil(dropped)
        XCTAssertTrue(diagnostics.values.contains { $0.code == .queueFull })
        await client.shutdown()
    }

    func testSplitsMultiEvent413WithoutChangingIDs() async throws {
        let transport = TestTransport([
            .response(status: 413, retryAfter: nil),
            .response(status: 202, retryAfter: nil),
            .response(status: 202, retryAfter: nil),
        ])
        let config = try makeConfig(batchSize: 2)
        let (client, _, _) = try await makeClient(config: config, transport: transport)
        let first = try await client.track("first")
        let second = try await client.track("second")
        await client.flush()
        let bodies = await transport.bodies()
        XCTAssertEqual(bodies.count, 3)
        XCTAssertTrue(bodies[1].contains(first!))
        XCTAssertTrue(bodies[2].contains(second!))
        await client.shutdown()
    }

    func testDropsStaleEventsBeforeDelivery() async throws {
        let diagnostics = LockedDiagnostics()
        let config = try makeConfig(eventTTLMilliseconds: 60_000) {
            diagnostics.append($0)
        }
        let clock = TestClock()
        let (client, transport, _) = try await makeClient(config: config, clock: clock)
        _ = try await client.track("old_event")
        clock.advance(by: 60_001)
        await client.flush()
        let requestCount = await transport.requestCount()
        XCTAssertEqual(requestCount, 0)
        XCTAssertTrue(diagnostics.values.contains { $0.code == .staleEvent })
        await client.shutdown()
    }

    func testResetClearsQueueAndRotatesIdentity() async throws {
        let (client, transport, _) = try await makeClient()
        _ = try await client.track("before_reset")
        await client.reset()
        _ = try await client.track("after_reset")
        await client.flush()
        let bodies = await transport.bodies()
        let body = try XCTUnwrap(bodies.first)
        XCTAssertFalse(body.contains("before_reset"))
        XCTAssertTrue(body.contains("00000000-0000-4000-8000-000000000004"))
        await client.shutdown()
    }

    func testTerminalResponseDropsBatch() async throws {
        let diagnostics = LockedDiagnostics()
        let config = try makeConfig { diagnostics.append($0) }
        let transport = TestTransport([.response(status: 400, retryAfter: nil)])
        let (client, _, _) = try await makeClient(config: config, transport: transport)
        _ = try await client.track("bad_event")
        await client.flush()
        await client.flush()
        let requestCount = await transport.requestCount()
        XCTAssertEqual(requestCount, 1)
        XCTAssertEqual(diagnostics.values.first?.status, 400)
        await client.shutdown()
    }

    func testShutdownIsTerminal() async throws {
        let (client, _, _) = try await makeClient()
        await client.shutdown()
        do {
            _ = try await client.track("too_late")
            XCTFail("Expected validation error")
        } catch is PulsepondValidationError {
            // Expected.
        }
    }
}

private final class LockedDiagnostics: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PulsepondDiagnostic] = []

    var values: [PulsepondDiagnostic] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ diagnostic: PulsepondDiagnostic) {
        lock.lock()
        storage.append(diagnostic)
        lock.unlock()
    }
}
