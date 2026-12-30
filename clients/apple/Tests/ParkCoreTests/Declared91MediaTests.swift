import WebKit
import XCTest
#if os(macOS)
import AppKit
#endif
@testable import ParkCore

final class Declared91MediaTests: XCTestCase {
  private let address = "https://91porn.com/view_video.php?viewkey=demo01"

  @MainActor private func fixture(playback: Bool = false) async throws -> WKWebView {
    #if os(macOS)
    _ = NSApplication.shared
    #endif
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    if playback {
      // Stand in for the page transport. No connection or real account.
      let stub = """
        window.calls=0;
        window.reply={u:'https://media.example.org/movie.m3u8?time=5&part=2'};
        window.fetch=async function(input,init) {
          calls++;
          const response=new Response(JSON.stringify(reply),{status:window.statusCode || 200});
          Object.defineProperties(response,{
            url:{value:new URL(input.url||input,location.href).href},
            redirected:{value:!!window.redirect}
          });
          return response;
        };
        window.XMLHttpRequest=class extends EventTarget {
          open(method,url){ this.responseURL=new URL(url,location.href).href; }
          send(){
            calls++; this.status=200; this.responseType='json'; this.response=reply;
            this.dispatchEvent(new Event('loadend'));
          }
        };
        """
      config.userContentController.addUserScript(WKUserScript(source:stub, injectionTime:.atDocumentStart,
                                                              forMainFrameOnly:true, in:.page))
      VerifiedSiteSession.installPlayback91(in:config, address:address)
    }
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
    let url = try XCTUnwrap(URL(string: address))
    view.loadHTMLString("""
      <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'">
      <div id="videodetails"><h4>Demo</h4>时长：00:06:20
      <div id="vid" class="video-js"><video class="vjs-tech"></video></div></div>
      """, baseURL: url)
    let end = ContinuousClock.now.advanced(by: .seconds(15))
    while view.isLoading || view.url != url {
      guard ContinuousClock.now < end else { throw URLError(.timedOut) }
      try await Task.sleep(for: .milliseconds(50))
    }
    _ = try await view.evaluateJavaScript("""
      var root=document.querySelector('#vid'), tech=root.querySelector('video');
      root.player={el:()=>root, tech:()=>({el:()=>tech})}; void 0
      """)
    return view
  }

  @MainActor private func activate(_ view: WKWebView) async throws {
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperty(document,'hidden',{value:false});
      """, arguments:[:],in:nil,contentWorld:.defaultClient)
    _ = try await view.callAsyncJavaScript(VerifiedSiteSession.inline91,arguments:[
      "address":address,"original":false,"start":false
    ],in:nil,contentWorld:.defaultClient)
    _ = try await view.callAsyncJavaScript("""
      globalThis.__eroko91Intent.detailTap=true;
      globalThis.__eroko91Stage.since=performance.now()-2500;
      """,arguments:[:],in:nil,contentWorld:.defaultClient)
  }

  @MainActor func testLateWorkResponseAfterOneTapSupersedesStaleDeclaration() async throws {
    let view=try await fixture(playback:true)
    let page=try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await view.evaluateJavaScript("""
      document.querySelector('#videodetails').replaceWith(root);
      root.insertAdjacentHTML('afterend','Runtime: <span class="video-info-span">00:06:20</span>');
      tech.setAttribute('data-src','/stale.mp4'); true
      """)
    try await activate(view)
    let first=try await page.playing91(in:view,prepared:true)
    XCTAssertTrue(first?.markup.removingPercentEncoding?.contains("stale.mp4") == true)
    let result=try await view.callAsyncJavaScript("""
      const r=await fetch('/vlk.php',{method:'POST'});
      const data=await r.json();
      for(let n=0;n<40 && !window.__eroko91Response();n++) await new Promise(r=>setTimeout(r,10));
      return data.u===reply.u && calls===1;
      """,arguments:[:],in:nil,contentWorld:.page)
    XCTAssertEqual(result as? Bool,true)
    func stage() async throws -> String? {
      try await view.callAsyncJavaScript(VerifiedSiteSession.inline91,arguments:[
        "address":address,"original":false,"start":true
      ],in:nil,contentWorld:.defaultClient) as? String
    }
    let next=try await stage()
    XCTAssertEqual(next,"nativeCandidate")
    let feature=try await page.playing91(in:view,prepared:true)
    XCTAssertEqual(feature?.duration,380)
    XCTAssertTrue(feature?.markup.removingPercentEncoding?.contains("movie.m3u8") == true)
    let positionCheck=try await page.playing91(in:view,prepared:true)
    XCTAssertEqual(positionCheck?.markup,feature?.markup)
    let actual=try await page.playing91(in:view)
    XCTAssertNil(actual)
    let retry=try await stage()
    XCTAssertEqual(retry,"nativeCandidate")
    let duplicate=try await page.playing91(in:view,prepared:true)
    XCTAssertNil(duplicate)
    let count=try await view.evaluateJavaScript("calls")
    XCTAssertEqual(count as? Int,1)
  }

  @MainActor func testTappedEmptyTechWaitsUnderLoadingCoverAndHonorsPause() async throws {
    let view=try await fixture(playback:true)
    try await activate(view)
    _ = try await view.callAsyncJavaScript("globalThis.__eroko91Stage.since=performance.now();",
                                            arguments:[:],in:nil,contentWorld:.defaultClient)
    let immediate=try await view.callAsyncJavaScript(VerifiedSiteSession.inline91,arguments:[
      "address":address,"original":false,"start":true,"cinema":true
    ],in:nil,contentWorld:.defaultClient)
    XCTAssertEqual(immediate as? String,"nativeCandidate")
    func state(_ user: Bool) async throws -> String? {
      let script = """
        globalThis.__eroko91Intent.user=user;
        globalThis.__eroko91Stage.since=performance.now();
        """ + VerifiedSiteSession.inline91
      return try await view.callAsyncJavaScript(script,arguments:[
        "address":address,"original":false,"start":true,"cinema":true,"user":user
      ],in:nil,contentWorld:.defaultClient) as? String
    }
    let loading=try await state(false)
    XCTAssertEqual(loading,"waiting")
    let paused=try await state(true)
    XCTAssertEqual(paused,"ready")
    let count=try await view.evaluateJavaScript("calls")
    XCTAssertEqual(count as? Int,0)
  }

  @MainActor func testResponseRequiresActivationValidWorkAndIndependentDuration() async throws {
    let view=try await fixture(playback:true)
    let page=try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    _ = try await view.evaluateJavaScript("""
      var x=new XMLHttpRequest(); x.open('POST','/vlk.php'); x.send(); true
      """)
    let unrequested=try await read(view)
    XCTAssertTrue(unrequested.isEmpty)
    try await activate(view)
    let approved=try await page.playing91(in:view,prepared:true)
    XCTAssertEqual(approved?.duration,380)
    for change in [
      "reply={u:'https://127.0.0.1/video.mp4'}; x.open('POST','/vlk.php'); x.send()",
      "reply={u:'https://media.example.org/movie.mp4',preview:true}; x.open('POST','/vlk.php'); x.send()",
      "reply={u:'https://media.example.org/movie.mp4',success:false}; x.open('POST','/vlk.php'); x.send()",
      "reply={u:'https://media.example.org/movie.mp4'}; x.open('POST','/vlk.php'); x.send(); document.querySelector('#videodetails').replaceWith(root)",
      "root.insertAdjacentHTML('afterend','时长: <span class=video-info-span>00:06:20</span><div class=paywall>members only</div>')"
    ] {
      _ = try await view.evaluateJavaScript(change + "; true")
      let denied=try await page.playing91(in:view,prepared:true)
      XCTAssertNil(denied,change)
    }
  }

  @MainActor func testOnlySuccessfulSameOriginPlaybackPOSTCanSupplyAResponse() async throws {
    let config=WKWebViewConfiguration()
    VerifiedSiteSession.installPlayback91(in:config,address:address+"&extra=1")
    XCTAssertTrue(config.userContentController.userScripts.isEmpty)
    let view=try await fixture(playback:true)
    try await activate(view)
    let page=try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    for request in [
      "await fetch('/vlk.php')",
      "await fetch('https://other.example.org/vlk.php',{method:'POST'})",
      "await fetch('/other.php',{method:'POST'})",
      "window.redirect=true; await fetch('/vlk.php',{method:'POST'})",
      "window.redirect=false; window.statusCode=403; await fetch('/vlk.php',{method:'POST'})"
    ] {
      _ = try await view.callAsyncJavaScript(request,arguments:[:],in:nil,contentWorld:.page)
      let denied=try await page.playing91(in:view,prepared:true)
      XCTAssertNil(denied,request)
    }
  }

  @MainActor private func read(_ view: WKWebView) async throws -> String {
    try await Rendered91Player.sample(in: view, url: XCTUnwrap(URL(string: address)))
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    return try await page.captureChoices(in:view)?.removingPercentEncoding ?? ""
  }

  @MainActor func testDetachedSourceCanBeRecoveredOnlyFromCurrentMedia() async throws {
    let view = try await fixture()
    _ = try await view.evaluateJavaScript("""
      root.player.getMedia=()=>({sources:[{src:'/main.php?id=1',type:'video/mp4'}]});
      root.player.options=()=>({sources:[{src:'/stale.mp4'}]}); void 0
      """)
    let choice = try await read(view)
    XCTAssertTrue(choice.contains("/main.php?id=1"))
    XCTAssertFalse(choice.contains("stale"))
    _ = try await view.evaluateJavaScript("""
      delete root.player.getMedia;
      root.insertAdjacentHTML('beforeend','<source hidden src="/wrong.mp4"><source src="/film.m3u8">');void 0
      """)
    let fromShell = try await read(view)
    XCTAssertTrue(fromShell.contains("/film.m3u8"))
    XCTAssertFalse(fromShell.contains("wrong"))
    XCTAssertFalse(fromShell.contains("main.php"))
  }

  @MainActor func testPreviewQualityAloneCannotStandInForTheFeature() async throws {
    let view = try await fixture()
    _ = try await view.callAsyncJavaScript("""
      Object.defineProperties(document.querySelector('video'),{
        currentSrc:{value:'https://91porn.com/clip.mp4'}, duration:{value:10},
        readyState:{value:4},currentTime:{value:2},paused:{value:false}
      });
      """, arguments:[:], in:nil, contentWorld:.defaultClient)
    _ = try await view.evaluateJavaScript("""
      root.player.currentSource=()=>({src:'/clip.mp4'});
      root.player.currentSources=()=>[{src:'/clip.mp4'}, {src:'/alt.mp4'}]; void 0
      """)
    let ambiguous = try await read(view)
    XCTAssertTrue(ambiguous.isEmpty)
    _ = try await view.evaluateJavaScript("""
      root.player.currentSources=()=>[{src:'/clip.mp4'}, {src:'/alt.mp4',duration:10},
        {src:'/bad.mp4',duration:380,preview:true}, {src:'/full.mp4',duration:380}]; void 0
      """)
    let confirmed = try await read(view)
    XCTAssertTrue(confirmed.contains("full.mp4"))
    for wrong in ["bad.mp4", "alt.mp4", "clip.mp4"] { XCTAssertFalse(confirmed.contains(wrong)) }
    let page = try XCTUnwrap(VerifiedDetail(source:"porn91",address:address))
    let actual = try await page.playing91(in:view)
    XCTAssertNil(actual)
    _ = try await view.evaluateJavaScript("root.player.ads={inAdBreak:()=>true}; void 0")
    let ad = try await read(view)
    XCTAssertTrue(ad.isEmpty)
  }

  @MainActor func testMediaCannotReviveInvalidHiddenOrRestrictedSources() async throws {
    let view = try await fixture()
    for code in [
      "root.player.getMedia=()=>({sources:[{src:'/clip.mp4',isAd:true}]})",
      "root.player.getMedia=()=>({sources:[{src:'https://127.0.0.1/file.mp4'}]})",
      "root.player.getMedia=()=>({sources:[{src:'/movie.mp4',duration:10}]})",
      "root.player.getMedia=()=>({sources:[{src:'/movie.mp4',hidden:true}]})",
      "root.player.getMedia=()=>{tech.replaceWith(tech.cloneNode());return {sources:[{src:'/decoy.mp4'}]}}",
      "tech=root.firstChild;root.player.getMedia=()=>({sources:[{src:'/full.mp4'}]});root.classList.add('vjs-ad-playing')",
      "root.classList.remove('vjs-ad-playing');document.body.insertAdjacentHTML('beforeend','<div class=paywall>members only</div>')"
    ] {
      _ = try await view.evaluateJavaScript(code + ";void 0")
      let capture = try await read(view)
      XCTAssertTrue(capture.isEmpty, code)
    }
  }

  @MainActor func testCurrentClipCannotLeakWhileAwaitingMetadata() async throws {
    let view = try await fixture()
    _ = try await view.evaluateJavaScript("""
      tech.setAttribute('src','/clip.mp4');
      root.player.currentSource=()=>({src:'/clip.mp4',duration:10});
      root.player.currentSources=()=>[{src:'/clip.mp4'}]; void 0
      """)
    let pending = try await read(view)
    XCTAssertTrue(pending.isEmpty)
    _ = try await view.evaluateJavaScript("""
      root.player.getMedia=()=>({sources:[{src:'/feature.m3u8',role:'main'}]}); void 0
      """)
    let full = try await read(view)
    XCTAssertTrue(full.contains("/feature.m3u8"))
    XCTAssertFalse(full.contains("/clip.mp4"))
  }
}
