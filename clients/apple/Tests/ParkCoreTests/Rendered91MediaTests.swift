import XCTest
import WebKit
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class Rendered91MediaTests: XCTestCase {
  private let address = "https://91porn.com/view_video.php?viewkey=demo01"

  @MainActor private func document(_ body: String) async throws -> WKWebView {
    #if os(macOS)
    _ = NSApplication.shared
    #endif
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
    let url = try XCTUnwrap(URL(string: address))
    let head = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'">"#
    view.loadHTMLString("<!doctype html><head>" + head + "</head><body>" + body + "</body>", baseURL: url)
    let until = ContinuousClock.now.advanced(by: .seconds(20))
    while ContinuousClock.now < until {
      try await Task.sleep(for: .milliseconds(50))
      if !view.isLoading, view.url == url { return view }
    }
    throw URLError(.timedOut)
  }

  @MainActor private func snapshot(_ view: WKWebView, wait: Bool = true) async throws -> String {
    let script = "const html=document.documentElement.outerHTML; return " + VerifiedVideoPage.document91
    let result = try await view.callAsyncJavaScript(script, arguments: ["waitForPlayer": wait],
                                                    in: nil, contentWorld: .defaultClient)
    return try XCTUnwrap(result as? String)
  }

  @MainActor private func play(_ view: WKWebView, file: String = "clip", duration: Int = 10) async throws {
    _ = try await view.callAsyncJavaScript("""
      const video=document.querySelector('video');
      for (const [key,value] of Object.entries({currentSrc:'https://cdn.example.org/'+file+'.mp4',
        duration, currentTime:2.75, paused:false, ended:false, readyState:4})) {
        Object.defineProperty(video,key,{value,configurable:true});
      }
      """, arguments: ["file":file, "duration":duration], in: nil, contentWorld: .defaultClient)
  }

  @MainActor private func stage(_ view: WKWebView, start: Bool = false, original: Bool = false,
                                url: String? = nil) async throws -> String {
    let value = try await view.callAsyncJavaScript(VerifiedSiteSession.inline91, arguments: [
      "address": url ?? address, "start": start, "original": original
    ], in: nil, contentWorld: .defaultClient)
    return try XCTUnwrap(value as? String)
  }

  @MainActor func testInline91KeepsControlsAndRestoresTheSamePlayer() async throws {
    let view = try await document("""
      <header>Search</header><div id="videodetails"><h4>Movie</h4>时长：00:06:20
        <div id="vid" class="video-js vjs-ad-playing"><video class="vjs-tech"></video>
        <button class="vjs-control">Pause</button></div></div><footer>Navigation</footer>
      """)
    _ = try await view.evaluateJavaScript("window.originalVideo=document.querySelector('video');true")
    try await play(view)
    let showing = try await stage(view, start: true)
    XCTAssertEqual(showing, "ready")
    let projected = try await view.evaluateJavaScript("""
      (() => {
        const root=document.querySelector('#vid'), rect=root.getBoundingClientRect();
        return getComputedStyle(document.querySelector('header')).clipPath!=='none' &&
          getComputedStyle(root.querySelector('button')).pointerEvents==='auto' &&
          originalVideo.playsInline && root.contains(originalVideo) &&
          Math.abs(originalVideo.getBoundingClientRect().width-rect.width)<2 &&
          Math.abs(originalVideo.getBoundingClientRect().height-rect.height)<2 &&
          Math.abs(rect.width-innerWidth)<2 && Math.abs(rect.top+rect.height/2-innerHeight/2)<2;
      })()
      """)
    XCTAssertEqual(projected as? Bool, true)
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91", address:address))
    let early = try await page.playing91(in: view)
    XCTAssertNil(early)
    _ = try await view.evaluateJavaScript("""
      document.querySelector('#vid').classList.remove('vjs-ad-playing');
      document.querySelector('#vid').insertAdjacentHTML('beforeend','<div class="vjs-ad-container" hidden><video></video></div>');
      document.body.insertAdjacentHTML('beforeend','<div class="recommendations"><video class="vjs-ad-loading"></video></div>');
      true
      """)
    try await play(view, file: "feature", duration: 380)
    let playing = try await stage(view, start: true)
    XCTAssertEqual(playing, "playing")
    let content = try await page.playing91(in: view)
    XCTAssertTrue(content?.markup.removingPercentEncoding?.contains("/feature.mp4") == true)
    let restored = try await stage(view, original: true)
    XCTAssertEqual(restored, "ready")
    let same = try await view.evaluateJavaScript("""
      originalVideo===document.querySelector('video') && !originalVideo.playsInline &&
        !document.querySelector('[data-eroko-stage91]') &&
        getComputedStyle(document.querySelector('header')).clipPath==='none'
      """)
    XCTAssertEqual(same as? Bool, true)
  }

  @MainActor func testInline91RequiresUnambiguousWorkAndHonorsLateGate() async throws {
    for body in ["<main><video></video><video></video></main>",
                 "<div id='videodetails'><video></video><video></video></div>",
                 "<aside><video id='vid'></video></aside>"] {
      let view = try await document(body)
      let state = try await stage(view, start: true)
      XCTAssertEqual(state, "waiting")
    }
    let view = try await document("<main><video id='vid'></video></main>")
    let other = try await stage(view, start: true, url: address + "other")
    XCTAssertEqual(other, "blocked")
    let first = try await stage(view)
    XCTAssertEqual(first, "ready")
    _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('afterbegin','<div class=paywall>Members only</div>');true")
    let gated = try await stage(view, start: true)
    XCTAssertEqual(gated, "blocked")
  }

  @MainActor func testInline91NeverRestartsAPausedMovieOrTakesOverPiP() async throws {
    let view = try await document("<main><video id='vid'></video></main>")
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    try await play(view, file:"movie", duration:380)
    let first = try await stage(view, start:true)
    XCTAssertEqual(first,"playing")
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperties(document.querySelector('video'), {
        paused:{value:true,configurable:true},currentTime:{value:0,configurable:true}
      })
      """, arguments:[:], in:nil, contentWorld:.defaultClient)
    let paused = try await stage(view,start:true)
    XCTAssertEqual(paused,"ready")
    try await play(view, file:"movie", duration:380)
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document.querySelector('video'),'webkitPresentationMode',{value:'picture-in-picture'})
      """, arguments:[:], in:nil, contentWorld:.defaultClient)
    let pip = try await page.playing91(in:view)
    XCTAssertNil(pip)
  }

  @MainActor func testPreparedHandoffRequiresSameFullMovieAtZero() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address:address))
    let view = try await document("""
      <div id="videodetails"><h4>Movie</h4>时长：00:06:20
        <div id="vid" class="video-js"><video class="vjs-tech"></video></div></div>
      """)
    try await play(view, file:"movie", duration:380)
    _ = try await view.callAsyncJavaScript("""
      const video=document.querySelector('video');
      Object.defineProperties(video,{paused:{value:true,configurable:true},currentTime:{value:0,configurable:true}});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let before = try await page.playing91(in:view, prepared:true)
    XCTAssertNil(before)
    let candidate = try await stage(view)
    XCTAssertEqual(candidate, "nativeCandidate")
    let ordinary = try await page.playing91(in:view)
    XCTAssertNil(ordinary)
    let prepared = try await page.playing91(in:view, prepared:true)
    XCTAssertEqual(prepared?.offsetMS,0)
    XCTAssertEqual(prepared?.running,false)
    XCTAssertTrue(prepared?.markup.removingPercentEncoding?.contains("/movie.mp4") == true)
    for change in [
      "document.querySelector('#vid').classList.add('vjs-ad-playing')",
      "document.querySelector('#vid').classList.remove('vjs-ad-playing'); Object.defineProperty(video,'duration',{value:10,configurable:true})",
      "Object.defineProperty(video,'duration',{value:99,configurable:true})",
      "Object.defineProperty(video,'duration',{value:380,configurable:true}); globalThis.__eroko91Intent.user=true"
    ] {
      _ = try await view.callAsyncJavaScript("const video=document.querySelector('video');" + change,
        arguments:[:],in:nil,contentWorld:.defaultClient)
      let denied = try await page.playing91(in:view,prepared:true)
      XCTAssertNil(denied)
    }
  }

  @MainActor func testOpeningAndDeclaredMovieStaySeparate() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91", address:address))
    for (children, valid) in [
      ("<source src='/feature.mp4'>", true),
      ("<source src='/feature.m3u8'>", true),
      ("", false),
      ("<source src='/ads/lead.mp4'>", false),
      ("<source src='/feature.mp4'><source src='/other.mp4'>", false),
      ("<source src='https://cdn.example.org/clip.mp4'>", false),
      ("<source hidden src='/feature.mp4'>", false),
      ("<source src='/feature.mp4?password=invalid'>", false)
    ] {
      let view = try await document("""
        <div id="videodetails"><h4>Example</h4>时长：00:06:20
          <div id="vid" class="video-js"><video>\(children)</video></div></div>
        """)
      try await play(view)
      _ = try await view.callAsyncJavaScript("""
        Object.defineProperties(document.querySelector('video'),{
          currentTime:{value:0,configurable:true},paused:{value:true,configurable:true}});
        """,arguments:[:],in:nil,contentWorld:.defaultClient)
      let state = try await stage(view)
      XCTAssertEqual(state,"nativeCandidate")
      let pair = try await page.playing91(in:view,prepared:true)
      XCTAssertEqual(pair != nil, valid, children)
      guard valid else { continue }
      XCTAssertEqual(pair?.duration,380)
      XCTAssertEqual(pair?.opening?.duration,10)
      XCTAssertTrue(pair?.markup.removingPercentEncoding?.contains("/feature.") == true)
      XCTAssertFalse(pair?.markup.removingPercentEncoding?.contains("clip.mp4") == true)
      XCTAssertTrue(pair?.opening?.markup.removingPercentEncoding?.contains("/clip.mp4") == true)
      _ = try await view.evaluateJavaScript("document.querySelector('#vid').classList.add('vjs-ad-playing');true")
      let managed = try await page.playing91(in:view,prepared:true)
      XCTAssertNil(managed)
    }
  }

  @MainActor func testManagedOpeningOnlyShowsTransportForCurrentClip() async throws {
    let view = try await document("""
      <header>Outside</header><div id="vid" class="video-js vjs-ad-playing">
        <video></video><button class="vjs-big-play-button">Play</button></div>
      """)
    try await play(view)
    _ = try await stage(view)
    func state() async throws -> [Double]? {
      try await view.callAsyncJavaScript(VerifiedSiteSession.transport91, arguments: [
        "address":address,"action":""
      ], in:nil,contentWorld:.defaultClient) as? [Double]
    }
    let clip = try await state()
    XCTAssertEqual(clip,[2.75,10,0])
    let covered = try await view.evaluateJavaScript("""
      getComputedStyle(document.querySelector('header')).clipPath!=='none' &&
      getComputedStyle(document.querySelector('button')).visibility==='hidden'
      """)
    XCTAssertEqual(covered as? Bool,true)
    _ = try await view.evaluateJavaScript("document.querySelector('#vid').classList.remove('vjs-ad-playing');true")
    try await play(view,file:"feature",duration:380)
    let movie = try await state()
    XCTAssertNil(movie)
    let restored = try await view.evaluateJavaScript("!document.querySelector('[data-eroko-transport91]')")
    XCTAssertEqual(restored as? Bool,true)
    try await play(view,file:"short",duration:10)
    let shortFilm = try await state()
    XCTAssertNil(shortFilm)
    _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend','<div id=videodetails>时长：00:06:20</div>');true")
    let lead = try await state()
    XCTAssertEqual(lead,[2.75,10,0])
    _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend','<div class=paywall>Members only</div>');true")
    let restricted = try await state()
    XCTAssertNil(restricted)
  }

  @MainActor func testFailedStartRetriesOnlyWhileTheUserHasNotInteracted() async throws {
    let view = try await document("""
      <div id="vid" class="video-js"><video class="vjs-tech"></video>
        <div hidden class="vjs-ad-container"><video></video></div></div>
      """)
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      Object.defineProperties(document.querySelectorAll('video')[1],{ended:{value:true},currentTime:{value:10}});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    _ = try await view.evaluateJavaScript("""
      const root=document.getElementById('vid'); window.count=0;
      root.player={el:()=>root,play(){window.count++;return Promise.reject(new DOMException('pending','AbortError'))}};
      true
      """)
    let first = try await stage(view,start:true)
    XCTAssertEqual(first,"start")
    let accepted = try await view.callAsyncJavaScript(VerifiedSiteSession.start91,
      arguments:["address":address,"useControl":false],in:nil,contentWorld:.page)
    XCTAssertEqual(accepted as? Bool,false)
    try await Task.sleep(for:.milliseconds(400))
    let retry = try await stage(view,start:true)
    XCTAssertEqual(retry,"start")
    _ = try await view.callAsyncJavaScript("""
      globalThis.__eroko91Intent.user=true; globalThis.__eroko91Intent.next=0;
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let paused = try await stage(view,start:true)
    XCTAssertEqual(paused,"ready")
  }

  @MainActor func testLatePlayButtonDoesNotDependOnAnExistingVideoOrPlayerAPI() async throws {
    for tech in ["", "<video></video>"] {
      let view = try await document("<video-js id='vid'>\(tech)</video-js>")
      _ = try await view.callAsyncJavaScript("""
        Object.defineProperty(document,'hidden',{value:false});
        const v=document.querySelector('video');
        if (v) Object.defineProperty(v,'paused',{value:false});
        """, arguments:[:],in:nil,contentWorld:.defaultClient)
      let waiting = try await stage(view, start:true)
      XCTAssertEqual(waiting,"ready")
      _ = try await view.callAsyncJavaScript("""
        globalThis.__eroko91Intent.attempts=6;
        """, arguments:[:],in:nil,contentWorld:.defaultClient)
      _ = try await view.evaluateJavaScript("""
        Object.defineProperty(document,'hidden',{value:false});
        var clicks=0, root=document.querySelector('#vid'), button=document.createElement('button');
        button.textContent='Play'; button.className='vjs-big-play-button';
        button.style.position='absolute'; button.style.zIndex='3';
        button.style.top='40%'; button.style.left='40%';
        button.onclick=()=>clicks++; root.append(button); true
        """)
      let request = try await stage(view, start:true)
      XCTAssertEqual(request,"control")
      let accepted = try await view.callAsyncJavaScript(VerifiedSiteSession.start91,
        arguments:["address":address,"useControl":true],in:nil,contentWorld:.page)
      XCTAssertEqual(accepted as? Bool,true)
      let noRepeat = try await stage(view, start:true)
      XCTAssertEqual(noRepeat,"ready")
      for change in ["button.type='submit'","button.removeAttribute('type');button.hidden=true",
                     "button.hidden=false;button.setAttribute('form','other')",
                     "button.removeAttribute('form');button.setAttribute('data-ad','1')"] {
        _ = try await view.evaluateJavaScript(change + "; true")
        _ = try await view.callAsyncJavaScript(VerifiedSiteSession.start91,
          arguments:["address":address,"useControl":true],in:nil,contentWorld:.page)
      }
      let taps = try await view.evaluateJavaScript("clicks")
      XCTAssertEqual(taps as? Int,1)
    }
  }

  @MainActor func testVideoJSControlCanBeStagedBeforeTheWorkTechExists() async throws {
    let view = try await document("""
      <div id="player_one" class="video-js">
        <button type="button" class="vjs-big-play-button">Play</button>
      </div>
      """)
    let staged = try await stage(view)
    XCTAssertEqual(staged, "ready")
    let noMedia = try await view.callAsyncJavaScript("return \(VerifiedVideoPage.player91)===null;",
      arguments: [:], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(noMedia as? Bool, true)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let choices = try await page.captureChoices(in: view)
    XCTAssertNil(choices)
    let ready = try await view.callAsyncJavaScript(Detail91Player.button,
      arguments: ["address": address, "label": "播放"], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(ready as? Bool, true)
    let inserted = try await view.callAsyncJavaScript("""
      const stage=globalThis.__eroko91Stage;
      stage.releaseButton();
      const video=document.createElement('video');
      video.id='player_one_html5_api';
      stage.root.prepend(video);
      const work=\(VerifiedVideoPage.work91Player);
      return work.player===video && work.displayPlayer===stage.root;
      """, arguments: [:], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(inserted as? Bool, true)
  }

  @MainActor func testWorkSelectorsRejectAmbiguousAndUnrelatedControls() async throws {
    let view = try await document("")
    let button = "<button type='button' class='vjs-big-play-button'>Play</button>"
    let shell = "<div class='video-js'>\(button)</div>"
    for (body, expected) in [
      ("<video id='player_one'></video>", "media"),
      ("<video id='player_one_html5_api'></video>", "media"),
      ("<div class='video-container'><video></video></div>", "media"),
      ("<div class='video-container'>\(shell)</div>", "control"),
      ("<div class='video-container'>\(shell)\(shell)</div>", "none"),
      ("<div class='video-container'><video></video></div><video></video>", "none"),
      ("<div class='video-container'><a href='/'><video id='player_one'></video></a></div>", "none"),
      ("<div class='video-container preview'><video></video></div>", "none"),
      ("<div id='player_one' class='video-js'>\(button)\(button)</div>", "none"),
      ("<div id='player_one' class='video-js'><button disabled class='vjs-big-play-button'>Play</button></div>", "none"),
      ("<div id='player_one' class='video-js'><a href='/'>\(button)</a></div>", "none"),
      ("<div id='player_one' class='video-js'><form>\(button)</form></div>", "none"),
      ("<div id='player_one' class='video-js'><video hidden></video>\(button)</div>", "none"),
      ("<div id='player_one' class='video-js vjs-ad-playing'>\(button)</div>", "none"),
      ("<div class='video-container'><aside>\(shell)</aside></div>", "none"),
      ("<div class='video-container' hidden>\(shell)</div>", "none"),
      ("<div class='video-container ad'>\(shell)</div>", "none"),
      ("<div class='video-container'><div class='ad'><video></video></div>\(shell)</div>", "none"),
      ("<div class='video-container'>\(shell)<p>需要付费后观看</p></div>", "blocked"),
      ("<div class='video-container'>\(shell)</div><div class='paywall'>Members only</div>", "blocked"),
      (shell, "none")
    ] {
      let result = try await view.callAsyncJavaScript("""
        document.body.innerHTML=body;
        const work=\(VerifiedVideoPage.work91Player);
        return work.gate ? 'blocked' : work.player ? 'media' : work.displayPlayer ? 'control' : 'none';
        """, arguments: ["body": body], in: nil, contentWorld: .defaultClient)
      XCTAssertEqual(result as? String, expected, body)
    }
  }

  @MainActor func testDetailButtonOnlyStagesTheVisiblePlayControlAndRejectsScriptedTaps() async throws {
    let view = try await document("""
      <main><div id="vid" class="video-js"><video></video>
        <button type="button" class="vjs-big-play-button">Play</button>
      </div></main>
      """)
    _ = try await view.evaluateJavaScript("""
      var original = document.querySelector('button');
      original.style.position = 'absolute';
      original.style.zIndex = '4';
      original.style.left = '45%';
      original.style.top = '45%';
      true
      """)
    let staged = try await stage(view)
    XCTAssertEqual(staged, "ready")
    @MainActor func prepare(_ url: String) async throws -> Bool {
      let prepared = try await view.callAsyncJavaScript(Detail91Player.button,
        arguments: ["address": url, "label": "播放"], in: nil, contentWorld: .defaultClient)
      return try XCTUnwrap(prepared as? Bool)
    }
    let mismatch = try await prepare(address + "other")
    XCTAssertFalse(mismatch)
    _ = try await view.evaluateJavaScript("original.setAttribute('data-ad','1');true")
    let ad = try await prepare(address)
    XCTAssertFalse(ad)
    _ = try await view.evaluateJavaScript("original.removeAttribute('data-ad');true")
    let ready = try await prepare(address)
    XCTAssertTrue(ready)
    let exact = try await view.evaluateJavaScript("""
      original.click();
      original === document.querySelector('[data-eroko-play91]') && original.getAttribute('aria-label')==='播放'
      """)
    XCTAssertEqual(exact as? Bool, true)
    _ = try await view.callAsyncJavaScript("Object.defineProperty(document,'hidden',{value:false})",
      arguments: [:], in: nil, contentWorld: .defaultClient)
    let accepted = try await view.callAsyncJavaScript(Detail91Player.expand,
      arguments: ["address": address], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(accepted as? Bool, false)
  }

  @MainActor func testDetailTapRecoversLoadedVideoAtZeroWithoutRepeatingGesture() async throws {
    let view = try await document("""
      <div id="videodetails">时长：00:06:20</div>
      <div id="vid" class="video-js"><video></video>
        <button type="button" class="vjs-big-play-button" hidden>Play</button></div>
      """)
    _ = try await stage(view)
    @MainActor func run(_ script: String) async throws -> Int {
      let value = try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
      return try XCTUnwrap(value as? Int)
    }
    _ = try await run("""
      Object.defineProperty(document,'hidden',{value:false});
      const s=globalThis.__eroko91Stage;
      s.activated=true;
      s.releaseButton=()=>{};
      const v=document.querySelector('video');
      for (const [key,value] of Object.entries({currentSrc:'https://cdn.example.org/intro.mp4',
          currentTime:0,duration:10,paused:true,readyState:4,networkState:2,ended:false})) {
        Object.defineProperty(v,key,{value,configurable:true});
      }
      globalThis.calls=0;
      v.play=async()=>{ globalThis.calls++; throw new Error("interrupted"); };
      return 0;
      """)
    let accepted = try await view.callAsyncJavaScript(Detail91Player.expand, arguments: ["address":address],
                                                      in:nil, contentWorld:.defaultClient)
    XCTAssertEqual(accepted as? Bool, true)
    let candidate = try await stage(view, start: true)
    XCTAssertEqual(candidate, "nativeCandidate")
    _ = try await stage(view, start: false)
    let before = try await run("return globalThis.calls")
    XCTAssertEqual(before, 0)
    for expected in [1,2,2] {
      _ = try await run("globalThis.__eroko91Intent.resumeAt=0; return 0")
      let state = try await stage(view, start: true)
      XCTAssertEqual(state, "ready")
      let calls = try await run("return globalThis.calls")
      XCTAssertEqual(calls, expected)
    }
    let control = try await view.callAsyncJavaScript(VerifiedSiteSession.transport91,
      arguments:["address":address, "action":""], in:nil, contentWorld:.defaultClient)
    XCTAssertEqual(control as? [Double], [0,10,1])
    _ = try await run("""
      globalThis.__eroko91Intent.user=true;
      Object.defineProperty(document.querySelector('video'),'currentSrc',{value:'https://cdn.example.org/next.mp4'});
      return 0;
      """)
    _ = try await stage(view, start: true)
    let afterPause = try await run("return globalThis.calls")
    XCTAssertEqual(afterPause, 2)
    let stale = try await view.callAsyncJavaScript(VerifiedSiteSession.transport91,
      arguments:["address":address, "action":""], in:nil, contentWorld:.defaultClient)
    XCTAssertNil(stale as? [Double])
    let released = try await run("return +!document.querySelector('[data-eroko-picture91],[data-eroko-transport91]')")
    XCTAssertEqual(released, 1)
  }

  @MainActor func testSeparateBreakReleasesInitialSuspensionBeforeResuming() async throws {
    let view = try await document("""
      <div id="vid" class="video-js"><video class="vjs-tech"></video></div>
      """)
    _ = try await stage(view)
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      globalThis.__eroko91Intent.detailTap=true;
      const root=document.querySelector('#vid');
      root.querySelector('video').style.display='none';
      root.insertAdjacentHTML('beforeend','<div class="vjs-ad-container"><video></video></div>');
      const v=root.querySelector('.vjs-ad-container video');
      for (const [key,value] of Object.entries({currentSrc:'https://cdn.example.org/intro.mp4',
          currentTime:0,duration:10,paused:true,readyState:4,ended:false})) {
        Object.defineProperty(v,key,{value,configurable:true});
      }
      v.play=async()=>{v.dataset.resumed='yes'};
      """, arguments:[:], in:nil, contentWorld:.defaultClient)
    let suspended = try await stage(view, start:false)
    XCTAssertEqual(suspended, "ready")
    let stillIdle = try await view.evaluateJavaScript("!document.querySelector('[data-resumed]')")
    XCTAssertEqual(stillIdle as? Bool, true)
    let active = try await stage(view, start:true)
    XCTAssertEqual(active, "ready")
    let resumed = try await view.evaluateJavaScript("!!document.querySelector('.vjs-ad-container video[data-resumed]')")
    XCTAssertEqual(resumed as? Bool, true)
  }

  @MainActor func testSourceLessTouchPlayerGetsOneComponentTap() async throws {
    let view = try await document("""
      <div id="vid" class="video-js">
        <div class="vjs-ad-container"><video></video></div><video class="vjs-tech"></video>
        <button class="vjs-big-play-button" type="button">Play</button>
      </div>
      """)
    _ = try await view.callAsyncJavaScript("Object.defineProperty(document,'hidden',{value:false});",
                                           arguments:[:],in:nil,contentWorld:.defaultClient)
    _ = try await view.evaluateJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      var taps=0, clicks=0, root=document.getElementById('vid'), b=root.querySelector('button');
      root.querySelector('.vjs-ad-container').style.visibility='hidden';
      b.style.position='absolute'; b.style.left='40%'; b.style.top='40%'; b.style.zIndex='3';
      b.onclick=()=>clicks++;
      root.player={el:()=>root,play:()=>Promise.resolve(),
        bigPlayButton:{el:()=>b, trigger:name=>{if (name==='tap') taps++}}}; true
      """)
    for action in ["control","tap","start"] {
      _ = try await view.callAsyncJavaScript("if(globalThis.__eroko91Intent) globalThis.__eroko91Intent.next=0",
                                             arguments:[:],in:nil,contentWorld:.defaultClient)
      let result = try await stage(view,start:true)
      XCTAssertEqual(result,action)
      let applied = try await view.callAsyncJavaScript(VerifiedSiteSession.start91,
        arguments:["address":address, "useControl":action != "start", "useTap":action == "tap"],
        in:nil,contentWorld:.page)
      XCTAssertEqual(applied as? Bool,true)
    }
    let counts = try await view.evaluateJavaScript("[clicks,taps]")
    XCTAssertEqual(counts as? [Int],[1,1])
    _ = try await view.evaluateJavaScript("root.querySelector('.vjs-ad-container').style.visibility='visible';true")
    let ambiguous = try await view.callAsyncJavaScript(VerifiedSiteSession.start91,
      arguments:["address":address,"useControl":true,"useTap":true],in:nil,contentWorld:.page)
    XCTAssertEqual(ambiguous as? Bool,false)
  }

  @MainActor func testEmptyVideoJSUsesOneMediaStartAndHonorsUserIntervention() async throws {
    let view = try await document("""
      <div id="vid" class="video-js"><video class="vjs-tech"></video>
        <button class="vjs-big-play-button" type="button">Play</button></div>
      """)
    _ = try await view.callAsyncJavaScript("Object.defineProperty(document,'hidden',{value:false});",
                                          arguments:[:],in:nil,contentWorld:.defaultClient)
    _ = try await view.evaluateJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      var root=document.getElementById('vid'), v=root.querySelector('video'), count=0;
      Object.assign(root.querySelector('button').style,{position:'absolute',top:'40%',left:'40%',zIndex:'3'});
      root.player={el:()=>root,tech:()=>({el:()=>v}),hasStarted:()=>false};
      v.play=()=>{count++;return Promise.reject(new DOMException('changed','AbortError'))}; true
      """)
    let control = try await stage(view,start:true)
    XCTAssertEqual(control,"control")
    func advance(_ script: String = "") async throws -> String {
      _ = try await view.callAsyncJavaScript("const i=globalThis.__eroko91Intent; i.next=0;" + script,
                                           arguments:[:],in:nil,contentWorld:.defaultClient)
      return try await stage(view,start:true)
    }
    let tap = try await advance()
    XCTAssertEqual(tap,"tap")
    let paused = try await advance("i.applied=2; i.user=true")
    XCTAssertEqual(paused,"ready")
    let prime = try await advance("i.user=false")
    XCTAssertEqual(prime,"prime")
    func playCountAfterPriming() async throws -> Int? {
      _ = try await view.callAsyncJavaScript(VerifiedSiteSession.prime91, arguments: ["address": address],
                                             in: nil, contentWorld: .page)
      return try await view.evaluateJavaScript("count") as? Int
    }
    _ = try await view.evaluateJavaScript("root.classList.add('vjs-ad-playing'); true")
    let blocked = try await playCountAfterPriming()
    XCTAssertEqual(blocked,0)
    _ = try await view.evaluateJavaScript("root.classList.remove('vjs-ad-playing'); true")
    let result = try await playCountAfterPriming()
    XCTAssertEqual(result,1)
    let check = try await advance("globalThis.__eroko91Stage.since=performance.now()-600")
    XCTAssertEqual(check,"nativeCandidate")
    let next = try await advance("globalThis.__eroko91Stage.since=performance.now()")
    XCTAssertEqual(next,"ready")
    let count = try await view.evaluateJavaScript("count")
    XCTAssertEqual(count as? Int,1)
  }

  @MainActor func testVideoJSMediaAppearingAfterClickUsesRealSrcFormats() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Example</h4>时长：00:06:20
        <div id="vid" class="video-js"><video preload="none"></video></div></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await view.evaluateJavaScript("""
      var root=document.getElementById('vid'), v=root.querySelector('video'), media={};
      root.player={el:()=>root,tech:()=>({el:()=>v}),getMedia:()=>media};true
      """)
    _ = try await stage(view)
    let before = try await page.playing91(in:view,prepared:true)
    XCTAssertNil(before)
    for declaration in ["'/feature.mp4'", "{src:'/feature.mp4'}", "[{src:'/feature.mp4'}]"] {
      _ = try await view.evaluateJavaScript("media={src:" + declaration + "}; true")
      let early = try await page.playing91(in:view,prepared:true)
      XCTAssertTrue(early?.markup.removingPercentEncoding?.contains("feature.mp4") == true)
      let playing = try await page.playing91(in:view)
      XCTAssertNil(playing)
    }
    for declaration in ["{src:'/ad.mp4',ad:true}", "{src:'/preview.mp4',preview:true}",
                        "{src:['/a.mp4','/b.mp4']}", "{src:{src:'/clip.mp4',duration:10}}", "{}"] {
      _ = try await view.evaluateJavaScript("media=" + declaration + "; true")
      let denied = try await page.playing91(in:view,prepared:true)
      XCTAssertNil(denied,declaration)
    }
  }

  @MainActor func testNativeDeclarationBeforeWebKitChoosesASource() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Example</h4>时长：00:06:20
        <div id="vid" class="video-js"><video preload="none"></video></div></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await view.evaluateJavaScript("""
      var root=document.getElementById('vid'), v=root.querySelector('video');
      root.player={el:()=>root,tech:()=>({el:()=>v}),currentSource:()=>({src:'/feature.mp4'})};true
      """)
    let unstaged = try await page.playing91(in:view,prepared:true)
    XCTAssertNil(unstaged)
    let ready = try await stage(view)
    XCTAssertEqual(ready,"ready")
    let early = try await page.playing91(in:view,prepared:true)
    XCTAssertEqual(early?.duration,380)
    XCTAssertTrue(early?.markup.removingPercentEncoding?.contains("feature.mp4") == true)
    let ordinary = try await page.playing91(in:view)
    XCTAssertNil(ordinary)
    _ = try await view.evaluateJavaScript("root.player.currentSource=()=>({src:'/clip.mp4',duration:10});true")
    let onlyClip = try await page.playing91(in:view,prepared:true)
    XCTAssertNil(onlyClip)
    _ = try await view.evaluateJavaScript("root.player.getMedia=()=>({sources:[{src:'/main.m3u8',duration:380}]});true")
    let pair = try await page.playing91(in:view,prepared:true)
    XCTAssertEqual(pair?.opening?.duration,10)
    XCTAssertTrue(pair?.opening?.markup.removingPercentEncoding?.contains("clip.mp4") == true)
    XCTAssertTrue(pair?.markup.removingPercentEncoding?.contains("main.m3u8") == true)
    for change in [
      "root.player.ads={isInAdMode:()=>true}",
      "delete root.player.ads;root.player.getMedia=()=>({sources:[{src:'/a.mp4',role:'main'},{src:'/b.mp4',role:'main'}]})",
      "delete root.player.getMedia;root.player.currentSource=()=>({src:'/clip.mp4',preview:true})",
      "root.player.currentSource=()=>({src:'/movie.mp4'});document.body.insertAdjacentHTML('afterbegin','<div class=paywall>Members only</div>')"
    ] {
      _ = try await view.evaluateJavaScript(change + ";true")
      let denied = try await page.playing91(in:view,prepared:true)
      XCTAssertNil(denied,change)
    }
  }

  @MainActor func testMetadataIsCheckedBeforeStartingThePagePlayer() async throws {
    let view = try await document("<div id='vid' class='video-js'><video></video></div>")
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      Object.defineProperties(document.querySelector('video'),{
        currentSrc:{value:'https://cdn.example.org/main.mp4'},paused:{value:true},
        currentTime:{value:0},networkState:{value:HTMLMediaElement.NETWORK_LOADING},
        readyState:{value:0,configurable:true},duration:{value:380}});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let loading = try await stage(view,start:true)
    XCTAssertEqual(loading,"ready")
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document.querySelector('video'),'readyState',{value:1});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let next = try await stage(view,start:true)
    XCTAssertEqual(next,"nativeCandidate")
  }

  @MainActor func testOnlyUntouchedStagedMovieCanBeHeldAtTheStart() async throws {
    let view = try await document("<div id='vid' class='video-js'><video></video></div>")
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    try await play(view,file:"feature",duration:380)
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document.querySelector('video'),'currentTime',{value:0.17,configurable:true});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let original = try await page.playing91(in:view)
    XCTAssertEqual(original?.atStart,false)
    _ = try await stage(view)
    let first = try await page.playing91(in:view)
    XCTAssertEqual(first?.atStart,true)
    for change in [
      "Object.defineProperty(v,'currentTime',{value:1.51,configurable:true})",
      "Object.defineProperty(v,'currentTime',{value:0.18});Object.defineProperty(v,'seeking',{value:true,configurable:true})",
      "Object.defineProperty(v,'seeking',{value:false});globalThis.__eroko91Intent.user=true"
    ] {
      _ = try await view.callAsyncJavaScript("const v=document.querySelector('video');" + change,
        arguments:[:],in:nil,contentWorld:.defaultClient)
      let changed = try await page.playing91(in:view)
      XCTAssertEqual(changed?.atStart,false)
    }
  }

  @MainActor func testBlobOpeningOnlyUsesVerifiedCurrentTechAndSeparateMovie() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Example</h4>时长：00:06:20
        <div id="vid" class="video-js"><video><source src="/feature.mp4"></video></div></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperties(document.querySelector('video'),{
        currentTime:{value:0},paused:{value:true},readyState:{value:2},duration:{value:10},
        currentSrc:{value:'blob:https://91porn.com/local'}});
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    _ = try await view.evaluateJavaScript("""
      var root=document.getElementById('vid'), api={el:()=>root,tech:()=>({el:()=>root.querySelector('video')}),
        currentSources:()=>[{src:'/alternate.mp4'}]};
      window.videojs={getPlayers:()=>({vid:api})}; true
      """)
    _ = try await stage(view)
    let unknown = try await page.playing91(in:view,prepared:true)
    XCTAssertNil(unknown)
    _ = try await view.evaluateJavaScript("api.currentSrc=()=>'/intro.mp4';true")
    let pair = try await page.playing91(in:view,prepared:true)
    XCTAssertTrue(pair?.opening?.markup.removingPercentEncoding?.contains("intro.mp4") == true)
    XCTAssertTrue(pair?.markup.removingPercentEncoding?.contains("feature.mp4") == true)
    _ = try await view.evaluateJavaScript("api.ads={isInAdMode:()=>true};true")
    let managed = try await page.playing91(in:view,prepared:true)
    XCTAssertNil(managed)
  }

  @MainActor func testDeclaredWorkPrecedesUnmarkedPrerollInBothPaths() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let encoded = #"<source src="/feature.m3u8">"#.utf8.map { String(format: "%%%02x", $0) }.joined()
    for declaration in [
      #"<source src="/feature.m3u8">"#,
      #"<source src="/ads/preroll.mp4"><source src="/feature.m3u8">"#,
      "<script>document.write(strencode2(\"\(encoded)\"))</script>"
    ] {
      let view = try await document("""
        <div id="videodetails"><h4>Movie</h4>时长：00:06:20
          <video id="vid" src="/clip.mp4">\(declaration)</video></div>
        """)
      try await play(view)
      let copy = try await snapshot(view)
      XCTAssertTrue(copy.contains("https://91porn.com/feature.m3u8"))
      let choice = try await page.captureChoices(in: view)?.removingPercentEncoding
      XCTAssertTrue(choice?.contains("feature.m3u8") == true)
      XCTAssertFalse(choice?.contains("/clip.mp4") == true)
      let early = try await page.playing91(in: view)
      XCTAssertNil(early)
    }
  }

  @MainActor func testPlayerSetupSkipsFlaggedAds() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Movie</h4>
        <video id="vid" data-setup='{"sources":[{"src":"/clip.mp4","ad":true},{"src":"/feature.mp4"}]}'></video>
      </div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let choice = try await page.captureChoices(in: view)?.removingPercentEncoding
    XCTAssertTrue(choice?.contains("/feature.mp4") == true)
    XCTAssertFalse(choice?.contains("/clip.mp4") == true)
  }

  @MainActor func testRejectedClipDoesNotEraseASeparateMovie() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    for clip in ["https://cdn.example.org/ads/clip.mp4", "blob:https://91porn.com/preroll",
                 "https://cdn.example.org/clip.mp4"] {
      let view = try await document("""
        <div id="videodetails"><h4>Demo</h4>时长: 00:06:20
        <video id="vid" src="\(clip)"><source src="\(clip)">
        <source src="/movie.m3u8"><source src="/movie-720.mp4"></video>
        <video id="player" src="/unrelated.mp4"></video></div>
        """)
      _ = try await view.callAsyncJavaScript("""
        const el=document.querySelector('#vid');
        Object.defineProperties(el,{currentSrc:{value:clip}, duration:{value:10}});
        document.querySelector('#player').style.opacity='0';
        """, arguments: ["clip":clip], in:nil, contentWorld:.defaultClient)
      let body = try await snapshot(view)
      XCTAssertFalse(body.contains("data-eroko-91-preroll"))
      XCTAssertFalse(body.contains(clip))
      XCTAssertTrue(body.contains(#"src="https://91porn.com/movie.m3u8""#))
      XCTAssertTrue(body.contains(#"src="https://91porn.com/movie-720.mp4""#))
      XCTAssertTrue(body.contains(#"unrelated.mp4" style="opacity: 0;" hidden"#))
      let captured = try await page.captureChoices(in: view)
      XCTAssertTrue(captured?.removingPercentEncoding?.contains("/movie.m3u8") == true)
      let original = try await view.evaluateJavaScript("document.querySelector('#vid').getAttribute('src')")
      XCTAssertEqual(original as? String, clip)
    }
  }

  @MainActor func testMarkedAdvertisementCannotReturnViaPlayerSrc() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    for markup in [
      #"<video id="vid" src="/intro.mp4"><source data-ad src="/intro.mp4"></video>"#,
      #"<video id="vid" src="/intro.mp4" data-setup='{"sources":[{"src":"/intro.mp4","ad":true}]}'></video>"#
    ] {
      let view = try await document("<main><h1>Demo</h1>\(markup)</main>")
      let captured = try await page.captureChoices(in:view)
      XCTAssertNil(captured)
      let body = try await snapshot(view, wait: false)
      XCTAssertTrue(body.contains("data-eroko-91-preroll"))
    }
  }

  func testAutoHandoffRequiresTheSameMovingMovie() {
    func sample(_ ms: Int64, _ duration: Double = 380, running: Bool = true, source: String = "work") -> VerifiedDetail.Playing91 {
      .init(markup:source, offsetMS:ms, running:running, duration:duration)
    }
    let start = sample(500)
    XCTAssertTrue(sample(1000).progressing(after:start))
    XCTAssertFalse(sample(500).progressing(after:start))
    XCTAssertFalse(sample(1000,10).progressing(after:sample(500,10)))
    XCTAssertFalse(sample(1000,running:false).progressing(after:start))
    XCTAssertFalse(sample(1000,source:"other").progressing(after:start))
    XCTAssertFalse(sample(18000).progressing(after:start))
  }

  @MainActor func testRunningLeadIsScopedToTheTransportAndNeverBecomesTheMovie() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Demo</h4>时长: 00:06:20
      <div id="vid" class="video-js"><video></video><div class="site-ui">Controls</div></div></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    func mirror(_ action: String) async throws -> String? {
      try await view.callAsyncJavaScript(VerifiedSiteSession.mirror91,
        arguments: ["address":address,"action":action], in:nil,contentWorld:.defaultClient) as? String
    }
    try await play(view)
    _ = try await view.callAsyncJavaScript(VerifiedSiteSession.inline91, arguments:[
      "address":address,"start":true,"original":false,"cinema":true
    ], in:nil,contentWorld:.defaultClient)
    let before = try await page.playing91(in:view,lead:true)
    XCTAssertNil(before)
    _ = try await view.callAsyncJavaScript(VerifiedSiteSession.transport91,
      arguments:["address":address,"action":""],in:nil,contentWorld:.defaultClient)
    let lead = try await page.playing91(in:view,lead:true)
    XCTAssertTrue(lead?.markup.removingPercentEncoding?.contains("/clip.mp4") == true)
    XCTAssertNil(lead?.upcoming)
    let hidden = try await view.evaluateJavaScript("getComputedStyle(document.querySelector('.site-ui')).clipPath!=='none'")
    XCTAssertEqual(hidden as? Bool,true)
    // The offscreen test view has no window. Model a foreground player
    // and check that the native transport can pause and resume its clock.
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      const v=document.querySelector('video');
      const set=value=>Object.defineProperty(v,'paused',{value,configurable:true});
      v.pause=()=>set(true);
      v.play=async()=>{set(false)};
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
    let started = try await mirror("begin")
    XCTAssertEqual(started,"running")
    let stopped = try await mirror("pause")
    XCTAssertEqual(stopped,"paused")
    let waiting = try await mirror("poll")
    XCTAssertEqual(waiting,"paused")
    let resumed = try await mirror("play")
    XCTAssertEqual(resumed,"running")
    let silent = try await view.evaluateJavaScript("document.querySelector('video').muted")
    XCTAssertEqual(silent as? Bool,true)
    _ = try await view.evaluateJavaScript("""
      document.querySelector('video').insertAdjacentHTML('beforeend','<source src="https://cdn.example.org/movie.mp4">');true
      """)
    let late = try await page.playing91(in:view,lead:true)
    XCTAssertEqual(late?.upcoming?.duration,380)
    XCTAssertTrue(late?.upcoming?.markup.removingPercentEncoding?.contains("/movie.mp4") == true)
    let notYet = try await page.playing91(in:view)
    XCTAssertNil(notYet)
    try await play(view,file:"movie",duration:380)
    let changed = try await mirror("poll")
    XCTAssertEqual(changed,"changed")
    let newLead = try await page.playing91(in:view,lead:true)
    XCTAssertNil(newLead)
    let ended = try await mirror("end")
    XCTAssertEqual(ended,"closed")
    let restored = try await view.evaluateJavaScript("document.querySelector('video').muted")
    XCTAssertEqual(restored as? Bool,false)
    let feature = try await page.playing91(in:view)
    XCTAssertEqual(feature?.markup,late?.upcoming?.markup)
  }

  @MainActor func testRunningLeadRejectsUnsafeAddressWrongWorkAndLatePermissionGate() async throws {
    let view = try await document("""
      <div id="vid" class="video-js vjs-ad-playing"><video></video></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await stage(view)
    for url in ["https://127.0.0.1/film.mp4","https://cdn.example.org/film.mp4?session=1",
                "blob:https://91porn.com/anything","https://ads.example.org/clip.mp4","http://cdn.example.org/clip.mp4"] {
      try await play(view)
      _ = try await view.callAsyncJavaScript("""
        Object.defineProperty(document.querySelector('video'),'currentSrc',{value:url,configurable:true});
        """,arguments:["url":url],in:nil,contentWorld:.defaultClient)
      _ = try await view.callAsyncJavaScript(VerifiedSiteSession.transport91,
        arguments:["address":address,"action":""],in:nil,contentWorld:.defaultClient)
      let denied = try await page.playing91(in:view,lead:true)
      XCTAssertNil(denied)
    }
    try await play(view)
    _ = try await view.callAsyncJavaScript(VerifiedSiteSession.transport91,
      arguments:["address":address,"action":""],in:nil,contentWorld:.defaultClient)
    let allowed = try await page.playing91(in:view,lead:true)
    XCTAssertNotNil(allowed)
    for other in [address+"0",address] {
      if other == address {
        _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('beforeend','<div class=paywall>Members only</div>');true")
      }
      let result = try await view.callAsyncJavaScript(VerifiedSiteSession.mirror91,
        arguments:["address":other,"action":"begin"],in:nil,contentWorld:.defaultClient)
      XCTAssertEqual(result as? String,"blocked")
    }
    let after = try await page.playing91(in:view,lead:true)
    XCTAssertNil(after)
  }

  @MainActor func testSeparateAdDoesNotRunDownTheMissingPlayerTimeout() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Demo</h4>时长: 00:06:20
        <div id="vid" class="video-js"><video class="vjs-tech"></video></div>
      </div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let ready = try await stage(view)
    XCTAssertEqual(ready, "ready")
    _ = try await view.callAsyncJavaScript("""
      var root=document.querySelector('#vid'), feature=root.querySelector('video');
      feature.style.display='none';
      root.insertAdjacentHTML('beforeend','<div class="vjs-ad-container"><video></video></div>');
      var ad=root.querySelector('.vjs-ad-container video');
      for (const [key,value] of Object.entries({currentSrc:'https://cdn.example.org/lead.mp4',
          duration:10, paused:false, ended:false, readyState:4})) Object.defineProperty(ad,key,{value});
      """, arguments:[:], in:nil, contentWorld:.defaultClient)
    for tick in 0..<42 {
      _ = try await view.callAsyncJavaScript("""
        Object.defineProperty(document.querySelector('.vjs-ad-container video'),'currentTime',
          {value: tick*0.23, configurable:true});
        """, arguments:["tick":tick], in:nil, contentWorld:.defaultClient)
      let state = try await stage(view, start: true)
      XCTAssertEqual(state, "ready")
    }
    let adChoice = try await page.playing91(in: view)
    XCTAssertNil(adChoice)
    _ = try await view.evaluateJavaScript("""
      document.querySelector('.vjs-ad-container').style.visibility='hidden';
      document.querySelector('.vjs-tech').style.display='block'; true
      """)
    try await play(view, file:"feature", duration:380)
    let playing = try await stage(view)
    XCTAssertEqual(playing, "playing")
    let choice = try await page.playing91(in: view)
    XCTAssertTrue(choice?.markup.removingPercentEncoding?.contains("/feature.mp4") == true)
  }

  @MainActor func testRetiredTechInSamePlayerAndAmbiguousReplacement() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Demo</h4>时长: 00:06:20
        <div id="vid" class="video-js"><video></video><video></video></div>
      </div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    try await play(view, file:"feature", duration:380)
    let ambiguous = try await page.playing91(in: view)
    XCTAssertNil(ambiguous)
    for change in ["old.style.visibility='hidden'", "old.style.visibility='visible';Object.defineProperty(old,'ended',{value:true})"] {
      _ = try await view.callAsyncJavaScript("const old=document.querySelectorAll('video')[1];"+change,
                                            arguments:[:], in:nil, contentWorld:.defaultClient)
      let playing = try await stage(view)
      XCTAssertEqual(playing, "playing")
      let current = try await page.playing91(in: view)
      XCTAssertEqual(current?.duration,380)
    }
    _ = try await view.evaluateJavaScript("document.body.insertAdjacentHTML('afterbegin','<div class=paywall>Members only</div>');true")
    let gated = try await stage(view, start: true)
    XCTAssertEqual(gated, "blocked")
  }

  @MainActor func testPrerollChangesOnSameElementBeforeHandoff() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let view = try await document("""
      <div id="videodetails"><h4>Movie</h4>时长: 00:06:20<video id="vid"></video></div>
      """)
    try await play(view)
    let pending = try await snapshot(view)
    XCTAssertEqual(pending, "PREROLL")
    let inert = try await snapshot(view, wait: false)
    XCTAssertTrue(inert.contains("data-eroko-91-preroll"))
    let before = try await page.captureChoices(in: view)
    XCTAssertNil(before)
    try await play(view, file: "feature", duration: 380)
    let final = try await snapshot(view)
    XCTAssertTrue(final.contains("/feature.mp4"))
    let stream = try await page.playing91(in: view)
    XCTAssertEqual(stream?.offsetMS, 2750)
    XCTAssertTrue(stream?.markup.removingPercentEncoding?.contains("/feature.mp4") == true)
    _ = try await view.evaluateJavaScript("document.querySelector('video').classList.add('vjs-ad-playing')")
    let blocked = try await page.playing91(in: view)
    XCTAssertNil(blocked)
  }

  @MainActor func testShortWorkIsPlayableUnlessPlayerReportsAnAdBreak() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Short film</h4>时长: 00:00:10
        <div id="vid" class="video-js"><video></video></div></div>
      """)
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    try await play(view)
    let clip = try await page.playing91(in: view)
    XCTAssertNotNil(clip)
    _ = try await view.evaluateJavaScript("""
      var root = document.getElementById('vid');
      root.player = {el:()=>root, ads:{isInAdMode:()=>true}, currentSource:()=>({src:'/clip.mp4'})}; void 0
      """)
    let ad = try await page.playing91(in: view)
    XCTAssertNil(ad)
    _ = try await view.evaluateJavaScript("root.player.ads.isInAdMode=()=>false; void 0")
    let again = try await page.playing91(in: view)
    XCTAssertNotNil(again)
  }

  @MainActor func testVideoJSKeepsTheOriginalSourceOnlyInPageWorld() async throws {
    let view = try await document("""
      <aside><video src="/decoy.mp4"></video></aside>
      <div id="videodetails"><h4>Movie</h4></div>
      <div class="video-js vjs-error" id="vid"><video id="vid_html5_api" src="blob:https://91porn.com/temporary"></video></div>
      """)
    _ = try await view.evaluateJavaScript("""
      window.videojs = {getPlayer: id => id === 'vid' ? {
        el: () => document.getElementById(id),
        currentSource: () => ({src:'blob:https://91porn.com/temporary'}),
        currentSources: () => [
          {src:'https://localhost/reject.mp4'},
          {src:'https://cdn.example.org/movie.php?v=1&v2=2', type:'application/x-mpegURL'}
        ]
      } : null}; void 0
      """)
    let pending = try await snapshot(view)
    XCTAssertEqual(pending, "SETTLING")
    try await Rendered91Player.sample(in: view, url: XCTUnwrap(URL(string: address)))
    let copy = try await snapshot(view)
    XCTAssertTrue(copy.contains("movie.php?v=1&amp;v2=2"))
    XCTAssertFalse(copy.contains("reject.mp4"))
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let result = try await page.captureChoices(in: view)
    XCTAssertTrue(result?.removingPercentEncoding?.contains("movie.php?v=1&amp;v2=2") == true)
    let unchanged = try await view.evaluateJavaScript("""
      !window.__eroko91Sources && document.querySelector('#vid video').getAttribute('src') === 'blob:https://91porn.com/temporary'
      """)
    XCTAssertEqual(unchanged as? Bool, true)
  }

  @MainActor func testVideoJSRejectsUnrelatedOrReplacedPlayers() async throws {
    let url = try XCTUnwrap(URL(string: address))
    let view = try await document(#"<div id="vid" class="video-js"><video></video></div>"#)
    for script in [
      "return document.body",
      "const el = root.firstChild; el.replaceWith(el.cloneNode()); return root",
      "root.classList.add('vjs-ad-playing'); return root"
    ] {
      _ = try await view.evaluateJavaScript("""
        var root = document.getElementById('vid');
        root.player = {el() { \(script) }, currentSource: () => ({src:'/decoy.mp4'})}; void 0
        """)
      try await Rendered91Player.sample(in: view, url: url)
      _ = try await view.evaluateJavaScript("root.classList.remove('vjs-ad-playing')")
      let pending = try await snapshot(view)
      XCTAssertEqual(pending, "SETTLING")
    }
    _ = try await view.evaluateJavaScript("""
      root.player = {el:()=>root, currentSource:()=>({src:'/movie.mp4'})}; void 0
      """)
    try await Rendered91Player.sample(in: view, url: XCTUnwrap(URL(string: address + "2")))
    let pending = try await snapshot(view)
    XCTAssertEqual(pending, "SETTLING")
  }

  @MainActor func testSelectRuntimeHLSInInertCopyAndVerifiedPreview() async throws {
    let view = try await document("""
      <aside><video src="/wrong.mp4"></video></aside>
      <main><h1>Demo</h1><video id="vid" src="blob:https://91porn.com/placeholder"></video></main>
      """)
    let pending = try await snapshot(view)
    XCTAssertEqual(pending, "SETTLING")
    let timedOut = try await snapshot(view, wait: false)
    XCTAssertTrue(timedOut.contains("placeholder"))
    _ = try await view.callAsyncJavaScript(
      "Object.defineProperty(document.querySelector('#vid'),'currentSrc',{value: value});",
      arguments: ["value": "https://cdn.example.org/main.m3u8?q=1&v=2"], in: nil, contentWorld: .defaultClient)
    let body = try await snapshot(view)
    XCTAssertTrue(body.contains("main.m3u8?q=1&amp;v=2"))
    let unchanged = try await view.evaluateJavaScript("document.querySelector('#vid').getAttribute('src')")
    XCTAssertEqual(unchanged as? String, "blob:https://91porn.com/placeholder")
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let captured = try await page.capture(in: view)
    let detail = try XCTUnwrap(captured)
    XCTAssertFalse(detail.html.contains("m3u8"))
    let choices = try XCTUnwrap(detail.playback?.removingPercentEncoding)
    XCTAssertTrue(choices.contains("main.m3u8?q=1&amp;v=2"))
    XCTAssertFalse(choices.contains("wrong"))
  }

  @MainActor func testDeferredSourceAndWorkScopedReuse() async throws {
    let view = try await document("""
      <div id="videodetails"><h4>Demo</h4><video>
        <source hidden src="/ad.mp4"><source data-src="/path/main.mp4?v=2">
      </video></div>
      """)
    let body = try await snapshot(view)
    XCTAssertTrue(body.contains(#"<video src="https://91porn.com/path/main.mp4?v=2">"#))
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let choices = try await page.captureChoices(in: view)
    let key = String(repeating: "a", count: 64)
    func read(_ url: String, _ field: String, _ partition: String) throws -> VerifiedSiteSession.Read {
      let input = ["url": url, "origin": "https://91porn.com/", "method": "GET",
                   "browserPartition": partition, field: String(url.suffix(6))]
      return try XCTUnwrap(VerifiedSiteSession.Read(source: "porn91", input: input))
    }
    let detail = try read(address, "detailWork", key)
    let result = try XCTUnwrap(VerifiedSiteSession.Rendered91Choice(markup: choices, read: detail, view: view))
    let playback = try read(address, "playbackWork", key)
    XCTAssertNil(result.response(for: detail, currentAddress: address))
    XCTAssertNil(result.response(for: playback, currentAddress: nil))
    let other = address.replacingOccurrences(of: "demo01", with: "demo02")
    XCTAssertNil(result.response(for: try read(other, "playbackWork", key), currentAddress: other))
    XCTAssertNil(result.response(for: try read(address, "playbackWork", String(repeating: "b", count: 64)), currentAddress: address))
    XCTAssertNotNil(result.response(for: playback, currentAddress: address))
  }

  @MainActor func testRuntimeSourceCannotDisplaceAccessChecks() async throws {
    let view = try await document("""
      <main><h1>Demo</h1><p>请先登录后观看</p><video id="vid" data-src="/blocked.m3u8"></video></main>
      """)
    let original = try await snapshot(view)
    XCTAssertTrue(original.contains("请先登录后观看"))
    XCTAssertFalse(original.contains("https://91porn.com/blocked"))
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    let choices = try await page.captureChoices(in: view)
    XCTAssertNil(choices)
  }

  @MainActor func testTypedSourcesSurviveRenderingAndVerifiedPlayback() async throws {
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    for (markup, path, type) in [
      (#"<video><source src="/feed?q=1&amp;x=2" type="application/vnd.apple.mpegurl; codecs=avc1"></video>"#,
       "feed?q=1&amp;x=2", "application/vnd.apple.mpegurl"),
      (#"<div class="video-js" data-setup='{"sources":[null,{"src":"/play.php?id=1","type":"video/MP4"}]}'><video src="blob:https://91porn.com/demo"></video></div>"#,
       "play.php?id=1", "video/mp4"),
      (#"<video data-setup='{"sources":[{"src":"/hls.php?key=2","type":"application/x-mpegURL"}]}'></video>"#,
       "hls.php?key=2", "application/x-mpegurl")
    ] {
      let view = try await document("<main><h1>Demo</h1>\(markup)</main>")
      let body = try await snapshot(view)
      XCTAssertTrue(body.contains("src=\"https://91porn.com/\(path)\""))
      XCTAssertTrue(body.contains("type=\"\(type)\""))
      let choice = try await page.captureChoices(in: view)
      let decoded = try XCTUnwrap(choice?.removingPercentEncoding)
      XCTAssertTrue(decoded.contains("<source src=\"https://91porn.com/\(path)\" type=\"\(type)\">"))
    }
  }

  @MainActor func testVideoJSTechIsMatchedByIdentityWithDOMPriority() async throws {
    let view = try await document("""
      <aside><video id="other"></video></aside>
      <main><h1>Demo</h1><div class="video-js vjs-error" id="vid">
        <video class="vjs-tech" id="vid_html5_api" src="blob:https://91porn.com/demo"></video>
      </div></main>
      """)
    let match = """
      const tech=document.querySelector('#vid_html5_api');
      tech.style.opacity='0';
      globalThis.__eroko91Sources=new WeakMap([
        [document.querySelector('#other'),[{src:'/wrong.mp4'}]],
        [tech,[{src:'/stream.php?sessionid=private',type:'video/mp4'},
               {src:'/stream.php?q=2',type:'audio/x-mpegurl'}]]
      ]);
      return \(VerifiedVideoPage.player91) === tech;
      """
    let matched = try await view.callAsyncJavaScript(match, arguments: [:], in: nil, contentWorld: .defaultClient)
    XCTAssertEqual(matched as? Bool, true)
    let body = try await snapshot(view)
    XCTAssertTrue(body.contains("https://91porn.com/stream.php?q=2"))
    XCTAssertTrue(body.contains(#"type="audio/x-mpegurl""#))
    XCTAssertFalse(body.contains("wrong.mp4"))
    XCTAssertFalse(body.contains("private"))
    _ = try await view.evaluateJavaScript("document.querySelector('#vid_html5_api').dataset.src='/preferred.mp4'")
    let preferred = try await snapshot(view)
    XCTAssertTrue(preferred.contains("https://91porn.com/preferred.mp4"))
    XCTAssertFalse(preferred.contains("stream.php"))
  }

  @MainActor func testRuntimeSourcesRejectPrivateAddressesAndNonMedia() async throws {
    let view = try await document("<main><h1>Demo</h1><video id='vid'></video></main>")
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    for src in ["https://127.0.0.1/demo.mp4", "https://[::1]/demo.mp4", "https://cdn.example.org:8080/demo.mp4",
                "https://user@cdn.example.org/demo.mp4", "https://host.internal/file", "https://host.local/file",
                "https://host.lan/file", "https://host.home/file", "https://host.localhost/file",
                "https://host.invalid/file", "https://host.test/file", "/stream.php?access_token=private",
                "/stream.php?%63ookie=private", "/index.html?q=video.mp4", "/image.png", "blob:https://91porn.com/id"] {
      let script = """
        globalThis.__eroko91Sources=new WeakMap([[document.querySelector('#vid'),[
          {src:src,type:'video/mp4'}, {src:'/stream.php'}, {src:'/feed?key=1',type:'text/html'}
        ]]]);
        """
      _ = try await view.callAsyncJavaScript(script, arguments: ["src": src], in: nil, contentWorld: .defaultClient)
      let pending = try await snapshot(view)
      XCTAssertEqual(pending, "SETTLING", src)
      let choices = try await page.captureChoices(in: view)
      XCTAssertNil(choices, src)
    }
  }

  @MainActor func testVideoJSDoesNotExposeHiddenAdvertisingOrRestrictedPlayers() async throws {
    let view = try await document("<main><h1>Demo</h1></main>")
    let page = try XCTUnwrap(VerifiedDetail(source: "porn91", address: address))
    for fragment in [
      "<div class='video-js vjs-ad-playing'><video></video></div>",
      "<div class='video-js' hidden><video></video></div>",
      "<div class='video-js'><video aria-hidden='true'></video></div>",
      "<div class='video-js'><video hidden></video></div>",
      "<div class='video-js'><video></video><video></video></div>",
      "<div class='video-js'><video></video></div><p>需要付费后观看</p>",
      "<div class='video-js'><video></video></div><p>您已达到今日观看上限</p>"
    ] {
      let script = """
        document.querySelector('main').innerHTML='<h1>Demo</h1>'+fragment;
        const tech=document.querySelector('video');
        tech.style.opacity='0';
        globalThis.__eroko91Sources=new WeakMap([[tech,[{src:'/wrong.mp4'}]]]);
        return \(VerifiedVideoPage.player91)===null;
        """
      let denied = try await view.callAsyncJavaScript(script, arguments: ["fragment": fragment],
                                                     in: nil, contentWorld: .defaultClient)
      XCTAssertEqual(denied as? Bool, true, fragment)
      let choices = try await page.captureChoices(in: view)
      XCTAssertNil(choices, fragment)
    }
  }
}
