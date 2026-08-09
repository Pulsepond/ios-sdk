import XCTest
@testable import Pulsepond

final class TransportTests: XCTestCase {
    func testNumericRetryAfterIsCappedBeforeMultiplication() {
        XCTAssertEqual(retryAfterMilliseconds("0", nowMilliseconds: 0), 0)
        XCTAssertEqual(retryAfterMilliseconds("29", nowMilliseconds: 0), 29_000)
        XCTAssertEqual(retryAfterMilliseconds("30", nowMilliseconds: 0), 30_000)
        XCTAssertEqual(
            retryAfterMilliseconds("9223372036854776", nowMilliseconds: 0),
            30_000
        )
        XCTAssertEqual(
            retryAfterMilliseconds("999999999999999999999999999999", nowMilliseconds: 0),
            30_000
        )
    }
}
