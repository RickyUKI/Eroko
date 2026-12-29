import Foundation
import XCTest
@testable import ParkCore

final class AppUpdateHostTests: XCTestCase {
    private func withBundle(_ path: String, test: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = root.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try test(bundle)
    }

    func testStandaloneOrIncompleteGuestUsesIPADownload() throws {
        try withBundle("Eroko.app") { bundle in
            let marker = bundle.appendingPathComponent("LCAppInfo.plist")
            XCTAssertNil(AppUpdateHost.resolveLiveContainerURL(hostHome: nil, bundleURL: bundle))
            XCTAssertNil(AppUpdateHost.resolveLiveContainerURL(hostHome: "/host", bundleURL: bundle))
            try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
            XCTAssertNil(AppUpdateHost.resolveLiveContainerURL(hostHome: "/host", bundleURL: bundle))
            try FileManager.default.removeItem(at: marker)
            try Data().write(to: marker)
            for home in [nil, "", "/", "relative/path"] {
                XCTAssertNil(AppUpdateHost.resolveLiveContainerURL(hostHome: home, bundleURL: bundle))
            }
        }
    }

    func testPrivateAndSharedGuestsReturnToPrimaryLiveContainer() throws {
        for path in ["host/Documents/Applications/app.eroko.reader.app",
                     "shared/LiveContainer/Applications/app.eroko.reader_123.app"] {
            try withBundle(path) { bundle in
                try Data().write(to: bundle.appendingPathComponent("LCAppInfo.plist"))
                let destination = AppUpdateHost.resolveLiveContainerURL(hostHome: "/host", bundleURL: bundle)
                XCTAssertEqual(destination?.absoluteString, "livecontainer://livecontainer-launch?bundle-name=ui")
            }
        }
    }
}
