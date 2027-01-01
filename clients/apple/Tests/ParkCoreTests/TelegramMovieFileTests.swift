import Foundation
import XCTest
@testable import ParkCore

final class TelegramMovieFileTests: XCTestCase {
    @MainActor func testShortRangesAreAppendedInOrderAndFileIsScopedToImport() async throws {
        let limit = TelegramTimelineMedia.chunkSize
        let expected = Data(repeating: 1, count: limit) + Data([2, 3, 4])
        var offsets = [Int64]()
        var progress = [Double]()
        var received: URL?
        try await TelegramTimelineMedia.MovieFile().write(length: Int64(expected.count), suffix: "mp4", next: { start, count in
            offsets.append(start)
            XCTAssertEqual(count, min(limit, expected.count - Int(start)))
            return expected.subdata(in: Int(start)..<(Int(start) + min(limit / 2, count)))
        }, progress: { progress.append($0) }, use: { url in
            received = url
            XCTAssertEqual(url.pathExtension, "mp4")
            XCTAssertEqual(try Data(contentsOf: url), expected)
            let folder = url.deletingLastPathComponent()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [url.lastPathComponent])
        })
        XCTAssertEqual(offsets, [0, Int64(limit / 2), Int64(limit)])
        XCTAssertEqual(progress.first, 0)
        XCTAssertEqual(progress.last, 1)
        XCTAssertEqual(progress, progress.sorted())
        let folder = try XCTUnwrap(received).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor func testImportFailureRemovesMovie() async throws {
        var received: URL?
        do {
            try await TelegramTimelineMedia.MovieFile().write(length: 2, suffix: "mov", next: { _, _ in
                Data([1, 2])
            }, progress: { _ in }, use: { url in
                received = url
                XCTAssertEqual(url.pathExtension, "mov")
                throw CocoaError(.fileWriteNoPermission)
            })
            XCTFail("Import failure must be propagated")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        let folder = try XCTUnwrap(received).deletingLastPathComponent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    @MainActor func testEmptyOrOversizedFinalRangeDoesNotReachImport() async throws {
        for last in [Data(), Data([2, 3])] {
            do {
                try await TelegramTimelineMedia.MovieFile().write(length: 2, suffix: "mp4", next: { offset, _ in
                    offset == 0 ? Data([1]) : last
                }, progress: { _ in }, use: { _ in XCTFail("Invalid movie") })
                XCTFail("Invalid range was accepted")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cannotDecodeContentData)
            }
        }
    }

    @MainActor func testCancellationAfterLastReadDoesNotReachImport() async throws {
        let transfer = Task { @MainActor in
            try await TelegramTimelineMedia.MovieFile().write(length: 2, suffix: "mp4", next: { offset, _ in
                if offset == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                return Data([1])
            }, progress: { _ in }, use: { _ in XCTFail("Cancelled movie") })
        }
        do {
            try await transfer.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }
}
