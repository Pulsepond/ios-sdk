import Foundation
import XCTest
@testable import Pulsepond

final class ProtocolTests: XCTestCase {
    func testRejectsRemoteHTTPAndEndpointQuery() throws {
        for endpoint in [
            "http://events.example.com/v1/batch",
            "https://events.example.com/v1/batch?token=secret",
        ] {
            XCTAssertThrowsError(
                try resolveConfig(
                    PulsepondConfig(
                        endpoint: URL(string: endpoint)!,
                        writeKey: testWriteKey,
                        environment: "test"
                    )
                )
            )
        }
    }

    func testAcceptsLocalHTTP() throws {
        _ = try resolveConfig(
            PulsepondConfig(
                endpoint: URL(string: "http://localhost:8787/v1/batch")!,
                writeKey: testWriteKey,
                environment: "test"
            )
        )
    }

    func testSerializesClosedIOSContract() throws {
        let event = try createEvent(
            config: makeConfig(),
            eventID: "00000000-0000-7000-8000-000000000001",
            eventName: "purchase_success",
            occurredAtMilliseconds: 1_700_000_000_123,
            identity: Identity(
                installationID: "00000000-0000-4000-8000-000000000002",
                sessionID: "00000000-0000-4000-8000-000000000003"
            ),
            properties: ["amount": .integer(42), "trial": .bool(false)]
        )
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(event.serialized.utf8)) as? [String: Any]
        )
        XCTAssertEqual(object["platform"] as? String, "ios")
        XCTAssertEqual(object["schema_version"] as? Int, 1)
        XCTAssertEqual(object["occurred_at"] as? String, "2023-11-14T22:13:20.123Z")
        XCTAssertEqual(Set(object.keys), [
            "anonymous_installation_id", "app_version", "environment", "event_id",
            "event_name", "occurred_at", "platform", "properties", "release",
            "schema_version", "session_id",
        ])
    }

    func testRejectsUnsafeProperties() throws {
        XCTAssertThrowsError(
            try createEvent(
                config: makeConfig(),
                eventID: "00000000-0000-7000-8000-000000000001",
                eventName: "app_open",
                occurredAtMilliseconds: 1,
                identity: Identity(
                    installationID: "00000000-0000-4000-8000-000000000002",
                    sessionID: "00000000-0000-4000-8000-000000000003"
                ),
                properties: ["query": .string(" personal data ")]
            )
        )
        XCTAssertThrowsError(
            try createEvent(
                config: makeConfig(),
                eventID: "00000000-0000-7000-8000-000000000001",
                eventName: "app_open",
                occurredAtMilliseconds: 1,
                identity: Identity(
                    installationID: "00000000-0000-4000-8000-000000000002",
                    sessionID: "00000000-0000-4000-8000-000000000003"
                ),
                properties: ["amount": .integer(9_007_199_254_740_992)]
            )
        )
    }

    func testUUIDv7CarriesTimestampAndVersion() throws {
        let value = try SecureUUIDGenerator().v7(timestampMilliseconds: 1_700_000_000_000)
        XCTAssertTrue(value.range(of: "^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", options: .regularExpression) != nil)
        XCTAssertEqual(String(value.prefix(12)).replacingOccurrences(of: "-", with: ""), "018bcfe56800")
    }
}
