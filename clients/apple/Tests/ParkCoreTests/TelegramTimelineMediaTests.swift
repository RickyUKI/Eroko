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
          <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data: blob:">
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
                                 transport: String? = nil, viewer: Bool = false, start: Int = 0, byteCount: Int = 4,
                                 status: Int = 206, range: String = "bytes 0-3/10") async throws -> [String: Any]? {
        // Both URL resolution and transport are local fixtures. CSP disallows all network access.
        let script = TelegramWeb.timelineDOM + "\n" + #"""
            const bubble = document.querySelector('.bubble');
            const box = document.querySelector('.attachment');
            const movie = box.querySelector('video');
            if (movie) Object.defineProperty(movie, 'currentSrc', {configurable:true, value: address});
            const fetch = async (url, opts) => {
              if (url !== transport || opts.credentials !== 'omit' || opts.redirect !== 'error' ||
                  opts.headers.Range !== 'bytes=' + byteStart + '-' + (byteStart + byteCount - 1)) throw Error();
              globalThis.fetches = (globalThis.fetches || 0) + 1;
              if (byteCount === 65536) {
                const bytes = Uint8Array.from({length:65536}, (_,i) => i % 256);
                return new Response(bytes, {status, headers: {'Content-Range': 'bytes 0-65535/70000'}});
              }
              return new Response(new Uint8Array([1,2,3,4]), {status, headers: {'Content-Range': range}});
            };
            """# + "\n" + setup + "\n" + TelegramTimelineMedia.mediaScript
        return try await view.callAsyncJavaScript(script, arguments: [
            "expectedID": "-42", "expectedGroup": false, "fragment": "-42", "mediaMid": "25", "mediaIndex": 0,
            "operation": operation, "allowPlay": true, "byteStart": start, "byteCount": byteCount, "streamKey": "demo",
            "transport": transport ?? address, "viewerApproved": viewer, "requestedViewer": viewer && operation != "image",
            "jobKey": "job", "address": address, "status": status, "range": range
        ], in: nil, contentWorld: .defaultClient) as? [String: Any]
    }

    @MainActor func testViewerCanInsertMovieBeforeAssigningItsSource() async throws {
        let view = try await document()
        let waiting = try await read(view, setup: """
            box.innerHTML = '<span class="video-play">Play</span>';
            const whole = document.createElement('div');
            whole.className = 'media-viewer-whole active';
            whole.innerHTML = '<div class="media-viewer-mover center"><video></video></div>';
            document.body.append(whole);
            """, viewer: true)
        XCTAssertEqual(waiting?["waiting"] as? Bool, true)
        XCTAssertEqual(waiting?["bound"] as? Bool, true)
        XCTAssertNil(waiting?["data"])
        let opened = try await read(view, setup: """
            Object.defineProperty(document.querySelector('.center video'), 'currentSrc', {value: address})
            """, viewer: true)
        XCTAssertEqual(opened?["data"] as? String, "AQIDBA==")
        let moved = try await read(view, operation: "range", setup: """
            document.querySelector('.center').classList.remove('center')
            """, viewer: true)
        XCTAssertNil(moved?["data"])
    }

    @MainActor func testManualPreloaderIsPressedOnceAndRecognizesDelayedViewer() async throws {
        let view = try await document()
        let first = try await read(view, operation: "prepareMovie", setup: """
            box.classList.add('video-no-thumbnail')
            box.innerHTML = '<span class="preloader-container manual">Load</span>'
            box.dataset.taps = '0'
            box.addEventListener('ontouchstart' in window ? 'mousedown' : 'click', () => {
                box.dataset.taps = String(Number(box.dataset.taps) + 1)
            })
            """)
        XCTAssertEqual(first?["preloading"] as? Bool, true)
        let pending = try await read(view, operation: "prepareMovie")
        XCTAssertEqual(pending?["waiting"] as? Bool, true)
        let opened = try await read(view, operation: "prepareMovie", setup: """
            if (box.dataset.taps !== '1') throw Error('repeated tap')
            const root = document.createElement('div')
            root.className = 'media-viewer-whole active'
            document.body.append(root)
            """)
        XCTAssertEqual(opened?["requested"] as? Bool, true)
        XCTAssertNil(opened?["data"])
        let unverified = try await read(view)
        XCTAssertNil(unverified?["data"])
    }

    @MainActor func testWebKQualityRouteUsesOnlyTheSameDocumentForRanges() async throws {
        let view = try await document()
        let path = "https://web.telegram.org/k/hls/%7B%22id%22%3A%22123%22%7D"
        let file = "https://web.telegram.org/k/stream/%7B%22id%22%3A%22123%22%7D"
        for bad in ["https://example.invalid/k/hls/file", path + "/other", path + "?next=1", path + "#other"] {
            let result = try await read(view, address: bad)
            XCTAssertNil(result?["data"])
        }
        let result = try await read(view, address: path, transport: file)
        XCTAssertEqual(result?["data"] as? String, "AQIDBA==")
        XCTAssertNil(result?["address"])
        let chunk = try await read(view, operation: "range", address: path, transport: file)
        XCTAssertEqual(chunk?["data"] as? String, "AQIDBA==")
        let switched = try await read(view, operation: "range", address: file)
        XCTAssertNil(switched?["data"])
    }

    @MainActor func testPlayerProbeUsesValidatedHeaderAndStillChecksRestrictions() async throws {
        let view = try await document()
        let initial = try await read(view)
        XCTAssertEqual(initial?["data"] as? String, "AQIDBA==")
        for count in [1, 2] {
            let result = try await read(view, operation: "range", byteCount: count)
            XCTAssertEqual(result?["data"] as? String, Data([1,2].prefix(count)).base64EncodedString())
        }
        let blocked = try await read(view, operation: "range", setup: "bubble.classList.add('no-forwards')", byteCount: 2)
        XCTAssertNil(blocked?["data"])
    }

    @MainActor func testOpeningRangeServesProbeAndOverlappingPlayerReadsOnlyForBoundMovie() async throws {
        let view = try await document()
        let probe = try await read(view, byteCount: 65536)
        XCTAssertEqual(probe?["data"] as? String, Data(0..<32).base64EncodedString())
        for (offset, count) in [(0, 2), (0, 1024), (65534, 10)] {
            let chunk = try await read(view, operation: "range", start: offset, byteCount: count)
            let expected = Data((offset..<min(offset + count, 65536)).map { UInt8(truncatingIfNeeded: $0) })
            XCTAssertEqual(chunk?["data"] as? String, expected.base64EncodedString())
            XCTAssertEqual(chunk?["start"] as? Int, offset)
        }
        let next = try await read(view, operation: "range", start: 65536, range: "bytes 65536-65539/70000")
        XCTAssertEqual(next?["data"] as? String, "AQIDBA==")
        let calls = try await view.callAsyncJavaScript("return globalThis.fetches", arguments: [:], in: nil,
                                                      contentWorld: .defaultClient)
        XCTAssertEqual(calls as? Int, 2)
        let blocked = try await read(view, operation: "range", setup: "bubble.classList.add('no-forwards')", start: 32)
        XCTAssertNil(blocked?["data"])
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
        let full = try await read(view, operation: "range", start: 4, status: 200, range: "bytes 4-7/10")
        XCTAssertNil(full)
        let wrongOffset = try await read(view, operation: "range", start: 4, range: "bytes 1-4/10")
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

    @MainActor private func photoAlbum() async throws -> WKWebView {
        let view = try await document()
        // The tapped member (24) used to be first. Web K reordered it before
        // the request. Only a real event on its own container opens the viewer.
        _ = try await view.callAsyncJavaScript("""
            document.querySelector('.bubble').className = 'bubble photo is-album';
            const album = document.querySelector('.attachment');
            album.replaceChildren();
            function source(width, color) {
              const canvas = document.createElement('canvas');
              canvas.width = width;
              canvas.height = width / 2;
              const context = canvas.getContext('2d');
              context.fillStyle = color;
              context.fillRect(0, 0, width, width / 2);
              return canvas.toDataURL();
            }
            for (const mid of ['25', '24']) {
              const item = document.createElement('div');
              item.className = 'album-item';
              item.dataset.peerId = '-42';
              item.dataset.mid = mid;
              item.innerHTML = '<div class="album-item-media"><img class="media-photo"></div>';
              album.append(item);
              const image = item.querySelector('img');
              image.src = source(240, 'blue');
              await image.decode();
            }
            album.addEventListener('ontouchstart' in window ? 'mousedown' : 'click', event => {
              const element = event.target.closest('.album-item-media');
              const {peerId, mid} = element.closest('.album-item').dataset;
              const wholeDiv = document.createElement('div');
              wholeDiv.className = 'media-viewer-whole active';
              wholeDiv.innerHTML = '<div class="media-viewer-mover"><img class="thumbnail"></div>' +
                '<div class="media-viewer-mover center"><img class="thumbnail"></div>';
              document.body.append(wholeDiv);
              wholeDiv.querySelector('img').src = source(1600, 'red');
              const photo = wholeDiv.querySelector('.center img');
              photo.src = source(48, 'blue');
              window.appMediaViewer = {
                target: {peerId, mid, element}, wholeDiv,
                async loadFull() {
                  photo.src = source(1440, mid === '24' ? 'lime' : 'red');
                  await photo.decode();
                },
                close() { wholeDiv.remove(); }
              };
            });
            """, arguments: [:], in: nil, contentWorld: .page)
        return view
    }

    @MainActor private func viewer(_ view: WKWebView, setup: String = "", closing: Bool = false) async throws -> String? {
        try await view.callAsyncJavaScript(setup + "\n" + TelegramTimelineMedia.viewerScript, arguments: [
            "expectedID": "-42", "member": "24", "closing": closing
        ], in: nil, contentWorld: .page) as? String
    }

    @MainActor private func photo(_ view: WKWebView, prepare: Bool = false, allowPlay: Bool = true,
                                  approved: Bool = false, bound: Bool = false, setup: String = "",
                                  stream: String = "album", token: String = "") async throws -> [String: Any]? {
        let script = TelegramWeb.timelineDOM + "\n" + setup + "\n" + TelegramTimelineMedia.mediaScript
        return try await view.callAsyncJavaScript(script, arguments: [
            "expectedID": "-42", "expectedGroup": false, "fragment": "-42", "mediaMid": "25", "mediaIndex": 0,
            "operation": prepare ? "preparePhoto" : "image", "selectedMember": "24", "allowPlay": allowPlay,
            "requestedViewer": !prepare, "viewerApproved": approved, "viewerBound": bound, "streamKey": stream,
            "photoToken": token
        ], in: nil, contentWorld: .defaultClient) as? [String: Any]
    }

    @MainActor func testReopeningPhotoRevalidatesViewerAndExactBlobBeforeReuse() async throws {
        let view = try await photoAlbum()
        let request = try await photo(view, prepare: true)
        XCTAssertEqual(request?["requested"] as? Bool, true)
        let state = try await viewer(view, setup: "await window.appMediaViewer.wholeDiv.querySelector('.center img').decode()")
        XCTAssertEqual(state, "matched")
        let tiny = try await photo(view, allowPlay: false, approved: true)
        XCTAssertNil(tiny?["data"])
        let load = """
            const canvas = document.createElement('canvas')
            canvas.width = 960; canvas.height = 540;
            const image = document.querySelector('.center img');
            image.src = URL.createObjectURL(await new Promise(resolve => canvas.toBlob(resolve)));
            await image.decode();
            """
        let medium = try await photo(view, allowPlay: false, approved: true, bound: true, setup: load)
        XCTAssertNotNil(medium?["data"])
        XCTAssertEqual(medium?["cacheable"] as? Bool, true)
        let pending = try await photo(view, stream: "again", token: "album")
        XCTAssertNil(pending?["reuse"])
        let hit = try await photo(view, approved: true, stream: "again", token: "album")
        XCTAssertEqual(hit?["reuse"] as? Bool, true)
        XCTAssertNil(hit?["data"])
        let blocked = try await photo(view, approved: true, setup: "document.querySelector('.bubble').classList.add('no-forwards')",
                                      stream: "locked", token: "album")
        XCTAssertNil(blocked?["reuse"])
        XCTAssertEqual(blocked?["restricted"] as? Bool, true)
        let replaced = try await photo(view, approved: true, setup: "document.querySelector('.bubble').classList.remove('no-forwards');\n" + load,
                                       stream: "edited", token: "album")
        XCTAssertNil(replaced?["reuse"])
        XCTAssertNotNil(replaced?["data"])
    }

    @MainActor func testPhotoPreloaderCanOpenViewerWithoutSecondTap() async throws {
        let view = try await photoAlbum()
        let loading = try await photo(view, prepare: true, setup: """
            const button = document.createElement('span')
            button.className = 'preloader-container manual'
            document.querySelector('.album-item:last-child .album-item-media').append(button)
            """)
        XCTAssertEqual(loading?["preloading"] as? Bool, true)
        let opened = try await photo(view, prepare: true)
        XCTAssertEqual(opened?["requested"] as? Bool, true)
        let matched = try await viewer(view)
        XCTAssertEqual(matched, "matched")
    }

    @MainActor func testPhotoRequestWaitsForFullSizePixelsFromTheSelectedAlbumMember() async throws {
        let view = try await photoAlbum()
        let scrolling = try await photo(view, prepare: true, allowPlay: false)
        XCTAssertEqual(scrolling?["waiting"] as? Bool, true)
        let pending = try await viewer(view)
        XCTAssertEqual(pending, "pending")
        let request = try await photo(view, prepare: true)
        XCTAssertEqual(request?["requested"] as? Bool, true)
        let unapproved = try await photo(view)
        XCTAssertNil(unapproved?["data"])
        let state = try await viewer(view, setup: "await window.appMediaViewer.wholeDiv.querySelector('.center img').decode();")
        XCTAssertEqual(state, "matched")
        let clone = try await photo(view, approved: state == "matched")
        XCTAssertEqual(clone?["bound"] as? Bool, true)
        XCTAssertEqual(clone?["waiting"] as? Bool, true)
        let small = try await photo(view, approved: true, bound: true, setup: """
            const poster = document.querySelector('.center img');
            const tiny = document.createElement('canvas');
            tiny.width = 360; tiny.height = 240;
            poster.src = tiny.toDataURL();
            await poster.decode();
            """)
        XCTAssertEqual(small?["waiting"] as? Bool, true)
        XCTAssertNil(small?["data"])
        XCTAssertNil(clone?["data"])

        let loaded = try await viewer(view, setup: "await window.appMediaViewer.loadFull();")
        XCTAssertEqual(loaded, "matched")
        let result = try await photo(view, allowPlay: false, approved: loaded == "matched", bound: true)
        let encoded = try XCTUnwrap(result?["data"] as? String)
        let pixels = try await view.callAsyncJavaScript("""
            const image = new Image();
            image.src = 'data:image/jpeg;base64,' + encoded;
            await image.decode();
            const context = document.createElement('canvas').getContext('2d');
            context.drawImage(image, 0, 0, 1, 1);
            const [r, g, b] = context.getImageData(0, 0, 1, 1).data;
            return image.naturalWidth === 1440 && image.naturalHeight === 720 && g > 240 && r < 15 && b < 15;
            """, arguments: ["encoded": encoded], in: nil, contentWorld: .defaultClient)
        XCTAssertEqual(pixels as? Bool, true)
        let nodes = """
            const mover = document.querySelector('.center');
            const bubble = document.querySelector('.bubble');
            const peer = document.querySelector('.peer-title');
            """
        for update in [
            "mover.classList.add('no-forwards')",
            "mover.classList.remove('no-forwards'); bubble.classList.add('no-forwards')",
            "bubble.classList.remove('no-forwards'); peer.dataset.peerId = '-43'",
            "peer.dataset.peerId = '-42'; mover.replaceWith(mover.cloneNode(true))"
        ] {
            let changed = try await photo(view, approved: true, bound: true, setup: nodes + "\n" + update)
            XCTAssertTrue(changed?["data"] == nil, update)
        }
        let closed = try await viewer(view, closing: true)
        XCTAssertEqual(closed, "closed")
    }

    @MainActor func testProtectedOrMismatchedPhotoDoesNotOpenOrReuseAnotherViewer() async throws {
        let view = try await photoAlbum()
        let protected = try await photo(view, prepare: true, setup: "document.querySelector('.bubble').classList.add('no-forwards')")
        XCTAssertEqual(protected?["restricted"] as? Bool, true)
        let pending = try await viewer(view)
        XCTAssertEqual(pending, "pending")
        let request = try await photo(view, prepare: true, setup: "document.querySelector('.bubble').classList.remove('no-forwards')")
        XCTAssertEqual(request?["requested"] as? Bool, true)
        let wrongPeer = try await viewer(view, setup: "window.appMediaViewer.target.peerId = '-43';")
        XCTAssertEqual(wrongPeer, "mismatch")
        let wrongMember = try await viewer(view, setup: "Object.assign(window.appMediaViewer.target, {peerId:'-42', mid:'25'});", closing: true)
        XCTAssertEqual(wrongMember, "mismatch")
        let blocked = try await viewer(view, setup: """
            window.appMediaViewer.target.mid = '24';
            window.appMediaViewer.wholeDiv.classList.add('no-forwards');
            """)
        XCTAssertEqual(blocked, "restricted")
        let wrongElement = try await viewer(view, setup: """
            window.appMediaViewer.wholeDiv.classList.remove('no-forwards');
            window.appMediaViewer.target.element = document.querySelector('.album-item-media');
            """)
        XCTAssertEqual(wrongElement, "mismatch")
        let detached = try await viewer(view, setup: """
            const clone = document.querySelector('.album-item:last-child').cloneNode(true);
            window.appMediaViewer.target.element = clone.querySelector('.album-item-media');
            """)
        XCTAssertEqual(detached, "mismatch")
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
