import Foundation
import XCTest
@testable import ParkCore

final class SitePostTests: XCTestCase {
  private func parse(_ json: String, chapters: [String] = [],
                     file: StaticString = #filePath, line: UInt = #line) throws -> SitePostBody {
    let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    let post = try SitePostBody(fields)
    // Only legacy chapter IDs can appear without an associated video attachment.
    let ids = post.blocks.compactMap { block -> String? in
      if case .video(let id, _) = block { return id }
      return nil
    }
    XCTAssertEqual(ids.sorted(), (Array(post.videos.keys) + chapters).sorted(), file: file, line: line)
    return post
  }

  private func attachment(_ id: String, in post: SitePostBody) throws -> [String: Any] {
    let bytes = try XCTUnwrap(post.videos[id])
    return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
  }

  func testPublicPostRetainsOrderAndVideoRequestMetadata() throws {
    let post = try parse("""
      {"text":"Caption","media":[
        {"type":"image","url":"https://example.invalid/full","preview":"https://example.invalid/thumb"},
        {"type":"video","id":"clip","url":"https://example.invalid/demo.m3u8","format":"hls",
          "preview":"https://example.invalid/poster","headers":{"X-Sample":"fixture"}}
      ]}
      """)
    XCTAssertFalse(post.locked)
    XCTAssertFalse(post.hasPreviews)
    guard post.blocks.count == 3, case .text("Caption") = post.blocks[0],
          case .image("https://example.invalid/full") = post.blocks[1],
          case .video("clip", let poster) = post.blocks[2] else {
      return XCTFail("Expected caption, full image and video in source order")
    }
    XCTAssertEqual(poster, "https://example.invalid/poster")
    let video = try attachment("clip", in: post)
    XCTAssertEqual(video["url"] as? String, "https://example.invalid/demo.m3u8")
    XCTAssertEqual(video["format"] as? String, "hls")
    XCTAssertEqual(video["headers"] as? [String: String], ["X-Sample": "fixture"])
  }

  func testLegacyEpisodeAndResourceIDsStayStableWhenMediaAreSkipped() throws {
    let post = try parse("""
      {"media":[
        {"type":"video","episodeId":"part-1"},
        {"type":"image","blurred":true,"url":"https://example.invalid/private"},
        {"type":"video","resource":{"cacheKey":"sample","size":1024}},
        {"type":"video","id":"clip","episodeId":"part-2"},
        {"type":"video","id":"clip","episodeId":"duplicate"}
      ]}
      """)
    XCTAssertEqual(Set(post.videos.keys), ["part-1", "media:2", "clip"])
    XCTAssertEqual(try attachment("clip", in: post)["episodeId"] as? String, "part-2")
    let resource = try attachment("media:2", in: post)["resource"] as? [String: Any]
    XCTAssertEqual(resource?["cacheKey"] as? String, "sample")
  }

  func testPublicTrialUsesItsOwnURLAndNeverResolvesAnEpisodeOrResource() throws {
    let post = try parse("""
      {"media":[
        {"type":"video","id":"trial","previewOnly":true,"url":"https://example.invalid/sample.mp4"},
        {"type":"video","id":"deferred","previewOnly":true,"episodeId":"full","preview":"https://example.invalid/still"},
        {"type":"video","id":"chunk","previewOnly":true,"resource":{"cacheKey":"full","size":10}}
      ]}
      """)
    XCTAssertTrue(post.hasPreviews)
    XCTAssertEqual(try attachment("trial", in: post)["previewOnly"] as? Bool, true)
    XCTAssertEqual(try attachment("trial", in: post)["url"] as? String, "https://example.invalid/sample.mp4")
    guard post.blocks.count == 2, case .video("trial", _) = post.blocks[0],
          case .image("https://example.invalid/still") = post.blocks[1] else {
      return XCTFail("Only a direct public trial and an explicit still may be shown")
    }
  }

  func testPreviewImagesNeverFallBackToOriginals() throws {
    let post = try parse("""
      {"media":[
        {"type":"image","previewOnly":true,"url":"https://example.invalid/original","preview":"https://example.invalid/small"},
        {"type":"image","previewOnly":true,"url":"https://example.invalid/original","preview":"  "}
      ]}
      """)
    XCTAssertTrue(post.hasPreviews)
    guard post.blocks.count == 1, case .image("https://example.invalid/small") = post.blocks[0] else {
      return XCTFail("Original images must remain inaccessible")
    }
  }

  func testPostLevelPreviewAllowsOnlyExplicitPreviews() throws {
    let post = try parse("""
      {"previewOnly":true,"media":[
        {"type":"image","url":"https://example.invalid/full","preview":"https://example.invalid/still"},
        {"type":"video","id":"full","url":"https://example.invalid/full.mp4"},
        {"type":"video","id":"deferred","episodeId":"part"},
        {"type":"video","id":"sample","previewOnly":true,"url":"https://example.invalid/sample.mp4"}
      ]}
      """)
    XCTAssertTrue(post.hasPreviews)
    guard post.blocks.count == 2, case .image("https://example.invalid/still") = post.blocks[0],
          case .video("sample", _) = post.blocks[1] else {
      return XCTFail("A post-level preview must not expose unmarked originals")
    }
  }

  func testTrialWithBothResourceAndURLCannotSelectFullResource() throws {
    let post = try parse("""
      {"media":[{"type":"video","id":"clip","previewOnly":true,
        "preview":"https://example.invalid/poster","url":"https://example.invalid/sample.mp4",
        "resource":{"cacheKey":"full","size":1000}}]}
      """)
    XCTAssertTrue(post.videos.isEmpty)
    guard post.blocks.count == 1, case .image("https://example.invalid/poster") = post.blocks[0] else {
      return XCTFail("An ambiguous trial may only show its poster")
    }
  }

  func testLockedPostHasNoPlayableOrZoomableMedia() throws {
    let post = try parse("""
      {"locked":true,"media":[
        {"type":"image","url":"https://example.invalid/full","preview":"https://example.invalid/small"},
        {"type":"video","id":"clip","url":"https://example.invalid/clip.mp4"},
        {"type":"video","id":"part","episodeId":"part-1"}
      ]}
      """)
    XCTAssertTrue(post.locked)
    XCTAssertTrue(post.blocks.isEmpty)
    XCTAssertTrue(post.videos.isEmpty)
  }

  func testRestrictedAttachmentsDoNotBlockPublicSiblings() throws {
    let post = try parse("""
      {"media":[
        {"type":"image","blurred":true,"url":"https://example.invalid/private","preview":"https://example.invalid/thumb"},
        {"type":"video","locked":true,"url":"https://example.invalid/private.mp4"},
        {"type":"video","blurred":true,"episodeId":"private"},
        {"type":"image","url":"https://example.invalid/public"}
      ]}
      """)
    XCTAssertFalse(post.locked)
    XCTAssertTrue(post.hasPreviews)
    guard post.blocks.count == 1, case .image("https://example.invalid/public") = post.blocks[0] else {
      return XCTFail("Restricted attachments must be excluded from the gallery")
    }
  }

  func testEmptyAndTextOnlyPosts() throws {
    for json in ["{}", #"{"text":"  ","media":[]}"#, #"{"media":[{"type":"video","url":" "}]}"#] {
      XCTAssertTrue(try parse(json).blocks.isEmpty)
    }
    let text = try parse(#"{"text":"Hello","media":[]}"#)
    guard text.blocks.count == 1, case .text("Hello") = text.blocks[0] else {
      return XCTFail("Text-only posts are valid")
    }
  }

  func testLegacyChapterOnlyVideoDoesNotCreateAnAttachment() throws {
    let post = try parse("""
      {"media":[
        {"type":"video","id":"chapter","preview":"https://example.invalid/poster"},
        {"type":"video","id":"restricted","previewOnly":true}
      ]}
      """, chapters: ["chapter"])
    XCTAssertTrue(post.videos.isEmpty)
    guard post.blocks.count == 1, case .video("chapter", let poster) = post.blocks[0] else {
      return XCTFail("Expected a legacy chapter without a direct playback URL")
    }
    XCTAssertEqual(poster, "https://example.invalid/poster")
  }

  func testRepeatedVideoIDsKeepTheFirstPlayableSource() throws {
    let post = try parse("""
      {"media":[
        {"type":"video","id":"chapter"},
        {"type":"video","id":"chapter","url":"https://example.invalid/ignored.mp4"},
        {"type":"video","id":"direct","url":"https://example.invalid/first.mp4"},
        {"type":"video","id":"direct"}
      ]}
      """, chapters: ["chapter"])
    XCTAssertNil(post.videos["chapter"])
    XCTAssertEqual(try attachment("direct", in: post)["url"] as? String, "https://example.invalid/first.mp4")
    guard post.blocks.count == 2, case .video("chapter", _) = post.blocks[0],
          case .video("direct", _) = post.blocks[1] else {
      return XCTFail("Video identity changed or appeared twice")
    }
  }

  func testLegacyArticleVideoStillRequiresAChapterID() throws {
    let json = #"{"type":"video","id":"chapter","preview":"https://example.invalid/poster"}"#
    let block = try JSONDecoder().decode(SiteArticleBlock.self, from: Data(json.utf8))
    guard case .video("chapter", let url) = block else { return XCTFail("Expected legacy video block") }
    XCTAssertEqual(url, "https://example.invalid/poster")
    XCTAssertThrowsError(try JSONDecoder().decode(SiteArticleBlock.self, from: Data(#"{"type":"video","id":""}"#.utf8)))
  }

  func testDecodedSummaryCannotSupplyListingProvenanceOrPlayableAttachments() throws {
    let json = """
      {"id":"sample","title":"Demo","presentation":"post","listingSource":"demo",
       "isListingPost":true,"media":[{"type":"video","id":"clip","url":"https://example.invalid/demo.mp4"}],
       "blocks":[{"type":"video","id":"clip"}]}
      """
    let work = try JSONDecoder().decode(SiteWork.self, from: Data(json.utf8))
    XCTAssertEqual(work.id, "sample")
    XCTAssertFalse(work.hasListingSeed)
    XCTAssertFalse(work.isListingPost)
    XCTAssertFalse(work.subscriptionPost)
    XCTAssertNil(work.videoAttachment("clip"))
    XCTAssertThrowsError(try work.articleBlocks()) { error in
      guard case SiteReadError.malformed = error else { return XCTFail("Unexpected error: \(error)") }
    }
  }
}
