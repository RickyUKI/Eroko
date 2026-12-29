import Foundation
import XCTest
@testable import ParkCore

final class AppUpdateTests: XCTestCase {
    private func feed(version: String = "0.10.12", url: String? = nil, bundle: String = "app.eroko.reader",
                      minimum: String = "17.0", notes: String = "中文\n\n改进\n\nEnglish\n\nImprovements") throws -> Data {
        let link = url ?? "https://github.com/RickyUKI/Eroko/releases/download/v\(version)/Eroko-\(version).ipa"
        let release: [String: Any] = ["version": version, "size": 20674150, "minOSVersion": minimum,
                                      "downloadURL": link, "localizedDescription": notes]
        return try JSONSerialization.data(withJSONObject: [
            "identifier": "app.eroko.source", "apps": [["bundleIdentifier": bundle, "versions": [release]]]
        ])
    }

    func testCompareInstalledAppToStableVersionNumerically() throws {
        let data = try feed()
        for previous in ["0.10.9", "0.9.99", "0.10.11"] {
            XCTAssertEqual(try AppRelease.newer(in: data, than: previous)?.version, "0.10.12")
        }
        for current in ["0.10.12", "0.10.13", "0.11.0", "1.0.0"] {
            XCTAssertNil(try AppRelease.newer(in: data, than: current))
        }
        for invalid in ["", "0.10", "0.10.01", "0.10.13-beta", "0.-1.1", "1.0.0.1", "v0.10.12"] {
            let malformed = try feed(version: invalid)
            XCTAssertThrowsError(try AppRelease.newer(in: malformed, than: "0.10.0"))
            XCTAssertThrowsError(try AppRelease.newer(in: data, than: invalid))
        }
    }

    func testReleaseLinksNotesAndMinimumSystem() throws {
        let legacy = "https://github.com/RickyUKI/Eroko/releases/download/v0.10.12/Eroko-0.10.12-114-ios-arm64-unsigned.ipa"
        let release = try XCTUnwrap(AppRelease.newer(in: feed(url: legacy, minimum: "17.1.2"), than: "0.10.1"))
        XCTAssertEqual(release.releasePage.absoluteString, "https://github.com/RickyUKI/Eroko/releases/tag/v0.10.12")
        XCTAssertEqual(release.downloadURL.absoluteString, legacy)
        XCTAssertEqual(release.notes(locale: "zh-Hant"), "改进")
        XCTAssertEqual(release.notes(locale: "en"), "Improvements")
        XCTAssertFalse(release.supportsIOS(.init(majorVersion: 17, minorVersion: 1, patchVersion: 1)))
        XCTAssertTrue(release.supportsIOS(.init(majorVersion: 17, minorVersion: 1, patchVersion: 2)))
        let simple = try XCTUnwrap(AppRelease.newer(in: feed(notes: "One change"), than: "0.10.0"))
        XCTAssertTrue(simple.supportsIOS(.init(majorVersion: 17, minorVersion: 0, patchVersion: 0)))
        XCTAssertEqual(simple.notes(locale: "zh-Hans"), "One change")
    }

    func testUntrustedOrMalformedFeedsAreNotCurrent() throws {
        let base = "https://github.com/RickyUKI/Eroko/releases/download/v0.10.12/"
        for link in ["https://example.org/Eroko-0.10.12.ipa", "file:///tmp/app.ipa", base + "Eroko-0.10.12.ipa?x",
                     base + "Eroko-0.10.11.ipa", base + "Eroko-0.10.12-../other.ipa"] {
            let data = try feed(url: link)
            XCTAssertThrowsError(try AppRelease.newer(in: data, than: "0.10.12"))
        }
        for data in try [feed(bundle: "another.app"), feed(minimum: "x"), Data("<html>".utf8),
                         Data(#"{"identifier":"app.eroko.source","apps":[]}"#.utf8)] {
            XCTAssertThrowsError(try AppRelease.newer(in: data, than: "0.10.12"))
        }
    }

    func testLaunchCheckRequiresOptInAndNormalUnlockedLibraryFlow() throws {
        let defaults = ["adultConfirmed": true, "onboarded": true, "autoSourceUpdates": true]
        let enabled = defaults.merging(["autoAppUpdates": true]) { _, new in new }
        func permitted(_ settings: [String: Bool]) throws -> Bool {
            let data = try JSONSerialization.data(withJSONObject: settings)
            return try JSONDecoder().decode(LibraryPrivacy.self, from: data).permitsAppUpdateCheckOnLaunch
        }
        XCTAssertFalse(try permitted(defaults))
        XCTAssertTrue(try permitted(enabled))
        for override in [["incognito": true], ["adultConfirmed": false], ["onboarded": false], ["autoAppUpdates": false]] {
            XCTAssertFalse(try permitted(enabled.merging(override) { _, new in new }))
        }
    }

    @MainActor func testOnlyOneLaunchRequestAndManualRetry() async throws {
        let model = AppUpdateModel(installed: "0.10.9")
        let data = try feed()
        await model.check(automatic: true) {
            XCTAssertEqual(model.status, .checking)
            await model.check(automatic: false) { XCTFail("Duplicate request"); return data }
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertEqual(model.status, .idle)
        await model.check(automatic: true) { XCTFail("Repeated launch check"); return data }
        await model.check(automatic: false) { throw URLError(.timedOut) }
        XCTAssertEqual(model.status, .failed)
        await model.check(automatic: false) { Data() }
        XCTAssertEqual(model.status, .invalid)
        await model.check(automatic: false) { data }
        XCTAssertEqual(model.available?.version, "0.10.12")
        XCTAssertEqual(model.status, .available)
    }

    @MainActor func testCancellationDoesNotCommitStaleResult() async throws {
        let model = AppUpdateModel(installed: "0.10.12")
        let data = try feed()
        let task = Task { @MainActor in
            await model.check(automatic: true) {
                withUnsafeCurrentTask { $0?.cancel() }
                return data
            }
        }
        await task.value
        XCTAssertEqual(model.status, .idle)
        await model.check(automatic: true) { data }
        XCTAssertEqual(model.status, .current)
        XCTAssertNil(model.available)
    }
}
