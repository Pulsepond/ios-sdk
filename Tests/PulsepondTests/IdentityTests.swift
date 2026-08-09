import Foundation
import XCTest
@testable import Pulsepond

final class IdentityTests: XCTestCase {
    func testClosePersistsAnUpdateWhoseDrainHasNotBeenEnqueued() async {
        let storage = RecordingIdentityStorage()
        let hook = BlockingEnqueueHook()
        let writer = IdentityPersistenceWriter(
            storage: storage,
            beforeDrainEnqueue: { hook.pause() }
        )
        let expected = StoredIdentity(
            installationID: "00000000-0000-4000-8000-000000000001",
            sessionID: "00000000-0000-4000-8000-000000000002",
            sessionActivityMilliseconds: 1_700_000_000_000
        )
        let submit = Task.detached { writer.submit(expected) }
        await Task.detached { hook.waitUntilPaused() }.value

        await writer.close()

        XCTAssertEqual(storage.current, expected)
        hook.resume()
        await submit.value
    }

    func testPersistentIdentitySurvivesClientRecreation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let config = try makeConfig(persistence: .deviceStorage(namespace: "tests"))

        let firstTransport = TestTransport()
        let (first, _, _) = try await makeClient(
            config: config,
            transport: firstTransport,
            baseDirectory: directory
        )
        _ = try await first.track("first")
        await first.flush()
        let firstBodies = await firstTransport.bodies()
        let firstBody = try XCTUnwrap(firstBodies.first)
        await first.shutdown()

        let secondTransport = TestTransport()
        let (second, _, _) = try await makeClient(
            config: config,
            transport: secondTransport,
            baseDirectory: directory
        )
        _ = try await second.track("second")
        await second.flush()
        let secondBodies = await secondTransport.bodies()
        let secondBody = try XCTUnwrap(secondBodies.first)
        let firstObject = try event(from: firstBody)
        let secondObject = try event(from: secondBody)
        XCTAssertEqual(
            firstObject["anonymous_installation_id"] as? String,
            secondObject["anonymous_installation_id"] as? String
        )
        await second.shutdown()
    }

    func testSessionRotatesAfterThirtyMinutes() {
        let writer = IdentityPersistenceWriter(storage: MemoryIdentityStorage())
        var manager = IdentityManager(
            initial: StoredIdentity(
                installationID: nil,
                sessionID: nil,
                sessionActivityMilliseconds: nil
            ),
            uuid: TestUUIDGenerator(),
            writer: writer
        )
        let first = manager.current(nowMilliseconds: 1_000)
        let active = manager.current(nowMilliseconds: 1_000 + 30 * 60 * 1_000)
        let expired = manager.current(nowMilliseconds: 1_000 + 2 * 30 * 60 * 1_000 + 1)
        XCTAssertEqual(first.sessionID, active.sessionID)
        XCTAssertNotEqual(active.sessionID, expired.sessionID)
    }

    func testCorruptStorageFallsBackAndEmitsDiagnostic() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not-json".utf8).write(to: directory.appendingPathComponent("tests.identity.json"))
        let diagnostics = LockedIdentityDiagnostics()
        let config = try makeConfig(persistence: .deviceStorage(namespace: "tests")) {
            diagnostics.append($0)
        }
        let (client, _, _) = try await makeClient(config: config, baseDirectory: directory)
        _ = try await client.track("works")
        XCTAssertEqual(diagnostics.values.map(\.code), [.storageUnavailable])
        await client.shutdown()
    }

    private func event(from batch: String) throws -> [String: Any] {
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(batch.utf8)) as? [String: Any]
        )
        return try XCTUnwrap((root["events"] as? [[String: Any]])?.first)
    }
}

private final class RecordingIdentityStorage: IdentityStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var value = StoredIdentity(
        installationID: nil,
        sessionID: nil,
        sessionActivityMilliseconds: nil
    )

    var current: StoredIdentity {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func read() -> StoredIdentity { current }

    func write(_ value: StoredIdentity) {
        lock.lock()
        self.value = value
        lock.unlock()
    }
}

private final class BlockingEnqueueHook: @unchecked Sendable {
    private let paused = DispatchSemaphore(value: 0)
    private let resumed = DispatchSemaphore(value: 0)

    func pause() {
        paused.signal()
        resumed.wait()
    }

    func waitUntilPaused() {
        paused.wait()
    }

    func resume() {
        resumed.signal()
    }
}

private final class LockedIdentityDiagnostics: @unchecked Sendable {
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
