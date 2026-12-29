import CryptoKit
import Foundation
import XCTest
@testable import ParkCore

final class AppUpdateTests: XCTestCase {
    private func feed(version: String = "0.10.12", url: String? = nil, bundle: String = "app.eroko.reader",
                      minimum: String = "17.0", notes: String = "中文\n\n改进\n\nEnglish\n\nImprovements",
                      size: Int64 = 20674150, sha256: String? = String(repeating: "a", count: 64)) throws -> Data {
        let link = url ?? "https://github.com/RickyUKI/Eroko/releases/download/v\(version)/Eroko-\(version).ipa"
        var release: [String: Any] = ["version": version, "size": size, "minOSVersion": minimum,
                                      "downloadURL": link, "localizedDescription": notes]
        release["sha256"] = sha256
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

    func testPackageRequiresExactSizeAndDigest() throws {
        for hash in [nil, "", "abc", String(repeating: "z", count: 64), String(repeating: "0", count: 65)] {
            XCTAssertThrowsError(try AppRelease.newer(in: feed(sha256: hash), than: "0.10.9"))
        }
        XCTAssertThrowsError(try AppRelease.newer(in: feed(size: 0), than: "0.10.9"))
        let contents = Data("sample package".utf8)
        let hash = SHA256.hash(data: contents).map { String(format: "%02X", $0) }.joined()
        let size = Int64(contents.count)
        let release = try XCTUnwrap(AppRelease.newer(in: feed(size: size, sha256: hash), than: "0.10.9"))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for bytes in [contents.dropLast(), contents + Data([1]), Data(repeating: 0, count: contents.count)] {
            try bytes.write(to: file)
            XCTAssertThrowsError(try AppUpdatePackage.verify(file, release: release)) { error in
                XCTAssertTrue(error is AppUpdatePackage.Failure)
            }
        }
        try contents.write(to: file)
        var package: AppUpdatePackage? = try AppUpdatePackage.verify(file, release: release)
        let url = try XCTUnwrap(package?.url)
        XCTAssertEqual(url.lastPathComponent, "Eroko-0.10.12.ipa")
        XCTAssertEqual(try Data(contentsOf: url), contents)
        package = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPackageRedirectsAreLimitedToGitHubAssetHosts() throws {
        XCTAssertTrue(PackageTransfer.permitsRedirect(to: try XCTUnwrap(URL(string:
            "https://release-assets.githubusercontent.com/github-production-release-asset/a/b?sig=test"))))
        for value in ["http://objects.githubusercontent.com/x", "https://example.org/x", "file:///tmp/test.ipa",
                      "https://release-assets.githubusercontent.com.other.net/x",
                      "https://user@objects.githubusercontent.com/x", "https://objects.githubusercontent.com:123/x"] {
            XCTAssertFalse(PackageTransfer.permitsRedirect(to: try XCTUnwrap(URL(string: value))))
        }
        let config = try AppUpdateFeed.configuration(proxy: nil)
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCredentialStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertThrowsError(try AppUpdateFeed.configuration(proxy: "://"))
    }

    @MainActor func testPackageProgressStopsWhenResponseExceedsFeedSize() async throws {
        let release = try XCTUnwrap(AppRelease.newer(in: feed(size: 100), than: "0.10.9"))
        let (result, completion) = AsyncThrowingStream<AppUpdatePackage, Error>.makeStream()
        let transfer = PackageTransfer(release: release, progress: { XCTAssertEqual($0, 50) }, completion: completion)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: release.downloadURL)
        transfer.urlSession(session, downloadTask: task, didWriteData: 50,
                            totalBytesWritten: 50, totalBytesExpectedToWrite: NSURLSessionTransferSizeUnknown)
        transfer.urlSession(session, downloadTask: task, didWriteData: 51,
                            totalBytesWritten: 101, totalBytesExpectedToWrite: NSURLSessionTransferSizeUnknown)
        completion.finish()
        do {
            for try await _ in result { XCTFail("Oversized file was offered for export") }
            XCTFail("Expected size verification to fail")
        } catch AppUpdatePackage.Failure.integrity {}
    }

    @MainActor func testDownloadCancellationRetryAndVersionChange() async throws {
        let model = AppUpdateModel(installed: "0.10.9")
        let current = try feed()
        await model.check(automatic: false) { current }
        let transfer = model.download
        let cancelled = try XCTUnwrap(transfer.start { progress in
            progress(10)
            throw URLError(.timedOut)
        })
        XCTAssertTrue(transfer.isDownloading)
        XCTAssertNil(transfer.start { _ in XCTFail("Duplicate download"); throw CancellationError() })
        transfer.cancel()
        let retry = try XCTUnwrap(transfer.start { _ in throw AppUpdatePackage.Failure.integrity })
        await retry.value
        await cancelled.value
        guard case .invalid = transfer.state else { return XCTFail("Stale download replaced retry result") }
        let offline = try XCTUnwrap(transfer.start { _ in throw URLError(.notConnectedToInternet) })
        await offline.value
        guard case .failed = transfer.state else { return XCTFail("Expected a retryable network error") }
        let newer = try feed(version: "0.11.0")
        await model.check(automatic: false) { newer }
        guard case .idle = transfer.state else { return XCTFail("Old transfer still visible after update") }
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
