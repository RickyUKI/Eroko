import XCTest
@testable import ParkCore

final class ScreenPrivacyTests: XCTestCase {
    private func settings(_ flags: [String: Bool]) throws -> LibraryPrivacy {
        try JSONDecoder().decode(LibraryPrivacy.self, from: JSONSerialization.data(withJSONObject: flags))
    }

    func testOldPreferencesAndAllModeChanges() throws {
        let cases: [([String: Bool], ScreenPrivacyMode)] = [
            ([:], .off),
            (["secureScreen": false, "appLock": false], .off),
            (["secureScreen": true, "appLock": false], .hidden),
            (["secureScreen": false, "appLock": true], .locked),
            (["secureScreen": true, "appLock": true], .locked)
        ]
        for (flags, originalMode) in cases {
            let original = try settings(flags)
            XCTAssertEqual(original.screenPrivacy, originalMode)
            for target in [ScreenPrivacyMode.off, .hidden, .locked] {
                var updated = flags
                var writes = [String]()
                try original.applyScreenPrivacy(target) { name, enabled in
                    writes.append(name)
                    updated[name] = enabled
                    let interim = try settings(updated).screenPrivacy
                    XCTAssertTrue(interim == originalMode || interim == target)
                }
                XCTAssertEqual(try settings(updated).screenPrivacy, target)
                if originalMode == target { XCTAssertTrue(writes.isEmpty) }
                if originalMode == .locked && target != .locked { XCTAssertEqual(writes.last, "appLock") }
            }
        }
    }

    func testWriteFailureDoesNotUnlock() throws {
        let original = try settings(["appLock": true])
        var flags = ["appLock": true]
        XCTAssertThrowsError(try original.applyScreenPrivacy(.hidden) { name, enabled in
            if name == "appLock" { throw CocoaError(.fileWriteUnknown) }
            flags[name] = enabled
        })
        XCTAssertEqual(try settings(flags).screenPrivacy, .locked)
    }

    func testProtectionConcealsTitlesWithoutClearingPreferenceOrBlockingGenericNotifications() throws {
        for mode in [ScreenPrivacyMode.hidden, .locked] {
            var flags = ["subscriptionNotifications": true, "subscriptionNotificationPreview": true,
                         "adultConfirmed": true]
            let initial = try settings(flags)
            initial.applyScreenPrivacy(mode) { flags[$0] = $1 }
            let protected = try settings(flags)
            XCTAssertTrue(protected.permitsNotificationPresentation(includesPreview: false))
            XCTAssertFalse(protected.permitsNotificationPresentation(includesPreview: true))
            XCTAssertFalse(protected.showsSubscriptionTitles)
            XCTAssertEqual(protected.subscriptionNotificationPreview, true)
            protected.applyScreenPrivacy(.off) { flags[$0] = $1 }
            XCTAssertTrue(try settings(flags).permitsNotificationPresentation(includesPreview: true))
            flags["incognito"] = true
            XCTAssertFalse(try settings(flags).permitsNotificationPresentation(includesPreview: false))
        }
    }
}
