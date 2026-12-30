import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class TelegramTimelineMediaTests: XCTestCase {
    @MainActor func testMovieTypesAndBoundedResponses() {
        for brand in ["isom", "mp42", "iso6", "M4V ", "qt  "] {
            let data = Data(("0000ftyp" + brand).utf8)
            XCTAssertNotNil(TelegramTimelineMedia.movieType(data))
        }
        XCTAssertNil(TelegramTimelineMedia.movieType(Data("0000ftypavif".utf8)))
        XCTAssertNil(TelegramTimelineMedia.movieType(Data("#EXTM3U".utf8)))
        let data = Data([1, 2, 3])
        let result: [String: Any] = ["start": Int64(7), "size": Int64(10), "data": data.base64EncodedString()]
        XCTAssertEqual(TelegramTimelineMedia.decode(result, start: 7, count: 8, length: 10), data)
        XCTAssertNil(TelegramTimelineMedia.decode(result, start: 0, count: 8, length: 10))
        XCTAssertNil(TelegramTimelineMedia.decode(result, start: 7, count: 8, length: 11))
        XCTAssertNil(TelegramTimelineMedia.decode(result, start: 7, count: 2, length: 10))
        XCTAssertNil(TelegramTimelineMedia.decode(result, start: 7, count: 262145, length: 10))
    }

    @MainActor private func document() async throws -> WKWebView {
        #if os(macOS)
        _ = NSApplication.shared
        #endif
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 720), configuration: config)
        let url = TelegramWeb.home
        view.loadHTMLString("""
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:">
          <body><div id="column-center"><div class="chat" data-peer-id="-42">
          <div class="topbar"><div class="chat-info">
          <div class="user-title"><span class="peer-title" data-peer-id="-42">News</span></div>
          <div class="bottom"><span class="info">3 subscribers</span></div></div></div>
          <div class="bubbles"><div class="bubble video" data-peer-id="-42" data-mid="25">
          <div class="bubble-content-wrapper"><div class="bubble-content">
          <div class="attachment"><video class="media-video"></video></div>
          </div></div></div></div></div></div></body>
          """, baseURL: url)
        let deadline = ContinuousClock.now.advanced(by: .seconds(12))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard !view.isLoading else { continue }
            if view.url?.fragment == "-42" { return view }
            if view.url == url {
                _ = try await view.callAsyncJavaScript("location.hash = '-42'", arguments: [:], in: nil, contentWorld: .defaultClient)
            }
        }
        throw URLError(.timedOut)
    }

    @MainActor private func read(_ view: WKWebView, operation: String = "open", setup: String = "",
                                 address: String = "https://web.telegram.org/k/stream/example",
                                 status: Int = 206, range: String = "bytes 0-3/10") async throws -> [String: Any]? {
        // Both URL resolution and transport are local fixtures. CSP disallows all network access.
        let script = TelegramWeb.timelineDOM + "\n" + #"""
            const bubble = document.querySelector('.bubble');
            const box = document.querySelector('.attachment');
            const movie = box.querySelector('video');
            if (movie) Object.defineProperty(movie, 'currentSrc', {configurable:true, value: address});
            const fetch = async (url, opts) => {
              if (url !== address || opts.credentials !== 'omit' || opts.redirect !== 'error' ||
                  opts.headers.Range !== 'bytes=0-3') throw Error();
              return new Response(new Uint8Array([1,2,3,4]), {status, headers: {'Content-Range': range}});
            };
            """# + "\n" + setup + "\n" + TelegramTimelineMedia.mediaScript
        return try await view.callAsyncJavaScript(script, arguments: [
            "expectedID": "-42", "expectedGroup": false, "fragment": "-42", "mediaMid": "25", "mediaIndex": 0,
            "operation": operation, "allowPlay": true, "byteStart": 0, "byteCount": 4, "streamKey": "demo",
            "jobKey": "job", "address": address, "status": status, "range": range
        ], in: nil, contentWorld: .defaultClient) as? [String: Any]
    }

    @MainActor func testRangeBoundToOneMediaElementAndPermittedChat() async throws {
        let view = try await document()
        let media = TelegramTimelineMedia(view: view, chat: .init(id: "-42", title: "News", isGroup: false, latestID: nil),
                                          mid: "25", index: 0)
        do { _ = try await media.player(); XCTFail("Wrong storage partition") } catch {}
        media.stop()
        for address in ["https://example.invalid/k/stream/example", "https://web.telegram.org/k/private",
                        "blob:https://example.invalid/00000000-0000-0000-0000-000000000000"] {
            let invalid = try await read(view, address: address)
            XCTAssertNil(invalid)
        }
        let valid = try await read(view)
        XCTAssertEqual(valid?["data"] as? String, "AQIDBA==")
        XCTAssertNil(valid?["address"])
        let full = try await read(view, operation: "range", status: 200)
        XCTAssertNil(full)
        let wrongOffset = try await read(view, operation: "range", range: "bytes 1-4/10")
        XCTAssertNil(wrongOffset)
        let changed = try await read(view, operation: "range", address: "https://web.telegram.org/k/stream/replaced")
        XCTAssertNil(changed)
        let protected = try await read(view, operation: "range", setup: "bubble.classList.add('no-forwards')")
        XCTAssertNil(protected)
        let switched = try await read(view, operation: "range", setup: """
          bubble.classList.remove('no-forwards')
          document.querySelector('.peer-title').dataset.peerId = '-43'
          """)
        XCTAssertNil(switched)
    }

    @MainActor func testVideoCanStartBeforeWebKitSelectsCurrentSource() async throws {
        let view = try await document()
        let info = try await read(view, setup: """
            Object.defineProperty(movie, 'currentSrc', {configurable:true, value:''});
            movie.setAttribute('src', address)
            """)
        XCTAssertEqual(info?["data"] as? String, "AQIDBA==")
        let outside = try await read(view, operation: "range", setup: """
            Object.defineProperty(movie, 'currentSrc', {configurable:true, value:''});
            movie.setAttribute('src', 'https://example.org/k/stream/other')
            """)
        XCTAssertNil(outside)
    }

    @MainActor func testImageUsesRenderedPixelsAndRefusesPaidPreview() async throws {
        let view = try await document()
        let image = try await read(view, operation: "image", setup: """
            bubble.className = 'bubble photo'
            const picture = new Image()
            picture.className = 'media-photo'
            picture.src = document.createElement('canvas').toDataURL()
            box.replaceChildren(picture)
            await picture.decode()
            """)
        let encoded = try XCTUnwrap(image?["data"] as? String)
        let data = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertTrue(data.starts(with: [0xff, 0xd8, 0xff]))
        let paid = try await read(view, operation: "image", setup: "box.classList.add('is-buy')")
        XCTAssertNil(paid)
    }

    @MainActor func testStreamCanComeFromAnInlineSourceElement() async throws {
        let view = try await document()
        let result = try await read(view, setup: """
            Object.defineProperty(movie, 'currentSrc', {configurable:true, value:''});
            const source = document.createElement('source')
            source.src = address
            movie.append(source)
            """)
        XCTAssertEqual(result?["data"] as? String, "AQIDBA==")
    }

    @MainActor func testOnlyOneInlinePlayButtonOnUnprotectedMediaCanStartLoading() async throws {
        let view = try await document()
        let prepare = """
            const play = document.createElement('button')
            play.className = 'inline-video-play'
            play.textContent = 'Play'
            play.onclick = () => { box.dataset.clicked = 'yes' }
            box.replaceChildren(play)
            """
        let blocked = try await read(view, setup: prepare + "\nbox.classList.add('media-spoiler-container')")
        XCTAssertNil(blocked)
        let notClicked = try await view.callAsyncJavaScript("return !document.querySelector('.attachment').dataset.clicked",
                                                           arguments: [:], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(notClicked as? Bool, true)
        let pending = try await read(view, setup: prepare + "\nbox.classList.remove('media-spoiler-container')")
        XCTAssertEqual(pending?["waiting"] as? Bool, true)
        let clicked = try await view.callAsyncJavaScript("return document.querySelector('.attachment').dataset.clicked",
                                                        arguments: [:], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(clicked as? String, "yes")
    }
}
