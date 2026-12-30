import XCTest
@testable import ParkCore

final class LiveChatReconnectTests: XCTestCase {
    func testShortConnectionsDoNotResetTheBackoff() {
        var policy = LiveChatReconnect()
        XCTAssertEqual(policy.nextDelay(connectedFor: 0, failure: .Network), 1)
        XCTAssertEqual(policy.nextDelay(connectedFor: 1, failure: .Unavailable), 3)
        XCTAssertEqual(policy.nextDelay(connectedFor: 59, failure: nil), 7)
        XCTAssertNil(policy.nextDelay(connectedFor: 2, failure: .Timeout))
        XCTAssertEqual(policy.nextDelay(connectedFor: 60, failure: .Connection), 1)
    }

    func testNoAutomaticRetryWhenAccessNeedsUserAction() {
        for failure: SourceFailure in [.AccessDenied, .ConfirmationRequired, .LoginRequired,
                                        .LoginUnavailable, .SubscriptionRequired, .UnlockRequired, .DirectoryLocked,
                                        .FirewallBlocked, .Cancelled, .Unsupported, .Limit] {
            var policy = LiveChatReconnect()
            XCTAssertNil(policy.nextDelay(connectedFor: 120, failure: failure))
        }
    }
}
