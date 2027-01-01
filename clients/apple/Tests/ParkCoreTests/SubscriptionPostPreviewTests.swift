import Foundation
import XCTest
@testable import ParkCore

final class SubscriptionPostPreviewTests: XCTestCase {
  private let attachment = [
    "type": "image", "url": "https://example.invalid/original", "preview": "https://example.invalid/thumb"
  ]

  private func preview(_ post: [String: Any], locked: Bool = false, blurred: Bool = false,
                       onlyPreview: Bool = false) -> SubscriptionPostPreview {
    SubscriptionPostPreview(post, locked: locked, coverBlurred: blurred, onlyPreview: onlyPreview)
  }

  func testXUsesCaptionInsteadOfAuthorAndDropsTrailingMediaLinks() throws {
    let post: [String: Any] = [
      "title": "Example author", "text": "  新作\n \t 第二组   https://t.co/media  ",
      "date": "2024-01-01T00:00:00.125Z",
      "media": [attachment, ["type": "video", "url": "https://example.invalid/movie.mp4"]]
    ]
    let item = preview(post)
    XCTAssertEqual(item.excerpt, "新作 第二组")
    XCTAssertEqual(item.thumbnail, attachment["preview"])
    XCTAssertEqual(item.mediaCount, 2)
    XCTAssertEqual(try XCTUnwrap(item.date).timeIntervalSince1970, 1_704_067_200.125, accuracy: 0.001)
    guard case .text(let text) = try SitePostBody(post).blocks.first else {
      return XCTFail("Post detail should retain the complete caption")
    }
    XCTAssertEqual(text, post["text"] as? String)
  }

  func testRepostBylineUsesTheOriginalAccountAndPreservesTheCaption() {
    let post: [String: Any] = [
      "title": "↻ @sharing · @original_1", "repostedBy": "sharing", "uploader": "original_1",
      "text": "Caption", "media": [attachment], "date": "2024-01-01T00:00:00Z"
    ]
    let item = preview(post)
    XCTAssertEqual(item.repostAuthor, "original_1")
    XCTAssertEqual(item.excerpt, "Caption")
    XCTAssertEqual(item.thumbnail, attachment["preview"])
    XCTAssertEqual(item.date, Date(timeIntervalSince1970: 1_704_067_200))
    XCTAssertNil(preview(["uploader": "original_1"]).repostAuthor)
    XCTAssertNil(preview(["repostedBy": "sharing"]).repostAuthor)
    for invalid in ["", "@invalid", "name\nextra", "name · note", String(repeating: "a", count: 16)] {
      XCTAssertNil(preview(["repostedBy": invalid, "uploader": "author"]).repostAuthor)
      XCTAssertNil(preview(["repostedBy": "sharing", "uploader": invalid]).repostAuthor)
    }
  }

  func testKeepsOrdinaryLinksAndBoundsUnicodeExcerpts() {
    let link = "https://t.co/article"
    XCTAssertEqual(preview(["text": link]).excerpt, link)
    XCTAssertEqual(preview(["text": link, "media": [attachment]]).excerpt, "")
    XCTAssertEqual(preview(["text": "More https://example.invalid/article https://example.invalid/original",
                            "media": [attachment]]).excerpt, "More https://example.invalid/article")
    let long = String(repeating: "👩🏽‍🎨", count: 240)
    XCTAssertEqual(preview(["text": long]).excerpt, String(long.prefix(220)))
    XCTAssertEqual(preview(["title": "Author"]).excerpt, "")
  }

  func testNeverUsesAnOriginalOrAnUnsafePreviewAddress() {
    let direct = ["type": "image", "url": "https://example.invalid/full"]
    XCTAssertNil(preview(["media": [direct]]).thumbnail)
    for address in ["http://example.invalid/a", "https:///missing", "https://user:pass@example.invalid/a",
                    "https://example.invalid/ stray", "file:///tmp/item", "data:image/jpeg;base64,AA=="] {
      let unsafe = ["type": "video", "preview": address]
      XCTAssertNil(preview(["media": [unsafe]]).thumbnail)
      XCTAssertEqual(preview(["media": [unsafe, attachment]]).thumbnail, attachment["preview"])
    }
  }

  func testMasksRestrictedPostsAndAttachmentsEvenWhenThereIsAnotherThumbnail() {
    let post: [String: Any] = ["text": "Hidden caption", "media": [attachment],
                               "repostedBy": "sharing", "uploader": "author"]
    var cases = [preview(post, locked: true), preview(post, blurred: true), preview(post, onlyPreview: true)]
    for flag in ["locked", "blurred", "sensitive", "possibly_sensitive", "previewOnly", "coverBlurred"] {
      var marked = post
      marked[flag] = true
      cases.append(preview(marked))
      var media: [String: Any] = attachment
      media[flag] = true
      var markedAttachment = post
      markedAttachment["media"] = [attachment, media]
      cases.append(preview(markedAttachment))
    }
    for item in cases {
      XCTAssertNil(item.thumbnail)
      XCTAssertNil(item.repostAuthor)
      XCTAssertTrue(item.excerpt.isEmpty)
    }
  }

  func testTimestampsAllowISOAndEpochFormatsWithoutInventingDates() {
    let expected = Date(timeIntervalSince1970: 1_704_067_200)
    for stamp: Any in ["2024-01-01T08:00:00+08:00", "2024-01-01", 1_704_067_200, 1_704_067_200_000] as [Any] {
      XCTAssertEqual(preview(["date": stamp]).date, expected)
    }
    XCTAssertEqual(preview(["uploaded": "2024-01-01T00:00:00Z"]).date, expected)
    XCTAssertNil(preview(["date": "not a date"]).date)
    XCTAssertNil(preview(["date": true]).date)
    XCTAssertNil(preview([:]).date)
  }
}
