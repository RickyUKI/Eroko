import Foundation
import WebKit

extension VerifiedSiteSession {
  public enum Stage91: String, Sendable {
    case waiting, blocked, ready, playing, nativeCandidate
  }

  // Identical filtering for discovery, the page-world action and inspection.
  // A retired tech sometimes retains its layout box with visibility:hidden.
  private static let activeTechs91 = #"""
    (() => {
      const all=root instanceof HTMLVideoElement ? [root] : Array.from(root.querySelectorAll('video'));
      const remaining=all.filter(v=>!v.ended && !v.closest('[hidden],[aria-hidden="true"],.hidden,.d-none') &&
        v.getClientRects().length);
      return remaining.filter(v=>getComputedStyle(v).visibility==='visible' ||
        (remaining.length===1 && v.parentElement===root && root.matches('.video-js,video-js')));
    })()
    """#

  // Only the unique, visible startup button belonging to this player.
  // Some versions install its click handler before creating a media tech.
  nonisolated static let playControl91 = #"""
    (() => {
      if (!root.matches('.video-js,video-js')) return null;
      const buttons=Array.from(root.querySelectorAll('button.vjs-big-play-button:enabled')).filter(b=>{
        if (b.form || b.hasAttribute('form') || b.hasAttribute('formaction') ||
            (b.hasAttribute('type') && b.type!=='button') ||
            b.closest('video-js,.video-js')!==root ||
            b.closest('a,form,[inert],[hidden],[aria-hidden="true"],[aria-disabled="true"],.vjs-ad-container,.ad,.ads,.advert,.preroll,.advertisement,[data-ad]'))
          return false;
        const box=b.getBoundingClientRect(), style=getComputedStyle(b);
        if (!box.width || !box.height || style.visibility!=='visible' || style.pointerEvents==='none' ||
            Number(style.opacity)===0) return false;
        return b.contains(document.elementFromPoint(box.x+box.width/2,box.y+box.height/2));
      });
      return buttons.length===1 ? buttons[0] : null;
    })()
    """#

  /// Show the site's own player, including its controls and any scheduled
  /// pre-roll. Keep the element in place so the site owns source changes.
  /// This projection never supplies an address to the native reader.
  static let inline91 = #"""
    if (location.href !== address) return 'blocked';
    const previous=globalThis.__eroko91Stage;
    function restore() {
      if (!previous) return;
      previous.mirror?.close();
      previous.events.abort();
      previous.root.removeAttribute('data-eroko-stage91');
      previous.root.removeAttribute('data-eroko-picture91');
      previous.root.removeAttribute('data-eroko-transport91');
      if (previous.restoreControls) previous.root.controls=true;
      document.adoptedStyleSheets=document.adoptedStyleSheets.filter(s=>s!==previous.sheet);
      for (const video of previous.inline) video.removeAttribute('playsinline');
      if (previous.controls) previous.root.removeAttribute('controls');
      delete globalThis.__eroko91Stage;
    }
    if (original) { restore(); delete globalThis.__eroko91Intent; return 'ready'; }
    const {gate,displayPlayer:root,player,preroll,breakPlayer}=\#(VerifiedVideoPage.work91Player);
    if (gate) return 'blocked';
    // Moving a tapped WKWebView from the button into the reader can leave
    // the selected media loaded but paused at zero. Continue only that
    // untouched element. Never click the site again or seek past a break.
    function resumeAtZero(stage,v) {
      const i=globalThis.__eroko91Intent;
      if (!start || !i?.detailTap || i.user || document.hidden || !stage?.root.isConnected ||
          document.fullscreenElement || document.webkitFullscreenElement || document.pictureInPictureElement ||
          !(v instanceof HTMLVideoElement) || !stage.root.contains(v) || !v.currentSrc ||
          v.webkitDisplayingFullscreen || v.webkitPresentationMode==='picture-in-picture' ||
          v.error || v.ended || v.seeking || !v.paused || v.readyState<1 || v.currentTime!==0 ||
          v.played.length || !v.getClientRects().length || v.closest('[hidden],[aria-hidden="true"],.hidden,.d-none')) return;
      if (i.resumeTech!==v || i.resumeSource!==v.currentSrc) {
        i.resumeTech=v; i.resumeSource=v.currentSrc; i.resumes=0; i.resumeAt=0;
      }
      if (i.resumes>=2 || i.attempts>=6 || performance.now()<i.resumeAt) return;
      i.resumes++;
      i.attempts++;
      i.resumeAt=performance.now()+650;
      try { v.play().catch(()=>{}); } catch {}
    }
    // A break can temporarily remove or hide the content tech entirely.
    // Keep the already staged player on screen. Its unique break may
    // replace the content tech before the reader has released suspension.
    function duringSwap() {
      const shell=previous?.root;
      if (!shell?.isConnected || !document.body?.contains(shell) ||
          !shell.matches('[data-eroko-stage91]') || !shell.getClientRects().length) return 'waiting';
      const videos=shell instanceof HTMLVideoElement ? [shell] : [...shell.querySelectorAll('video')];
      for (const v of videos) {
        if ((v!==shell && v.closest('.video-js,video-js')!==shell) || v.ended || v.error || !v.currentSrc ||
            !v.getClientRects().length || getComputedStyle(v).visibility!=='visible' ||
            Number(getComputedStyle(v).opacity)===0 || Number(getComputedStyle(shell).opacity)===0 ||
            v.closest('[hidden],[aria-hidden="true"],.hidden,.d-none')) continue;
        if (preroll && v===breakPlayer && v.paused && globalThis.__eroko91Intent?.detailTap &&
            v.currentTime===0 && !v.played.length && !videos.some(other=>other!==v && !other.paused && !other.ended)) {
          resumeAtZero(previous,v);
          return 'ready';
        }
        if (v.paused && v.played.length && globalThis.__eroko91Intent?.user) return 'ready';
        if (v.paused || v.readyState<2) continue;
        const clocks=previous.swapClocks ??= new WeakMap();
        if (clocks.get(v)!==v.currentTime) {
          clocks.set(v,v.currentTime);
          return 'ready';
        }
      }
      return 'waiting';
    }
    if (!root || !root.isConnected || !document.body?.contains(root)) return duringSwap();
    if (document.fullscreenElement || document.webkitFullscreenElement || document.pictureInPictureElement ||
        player?.webkitDisplayingFullscreen || player?.webkitPresentationMode==='picture-in-picture') return 'ready';
    const intent=globalThis.__eroko91Intent ??= {attempts:0, user:false, started:false, next:0};
    if (typeof appliedControl!=='undefined' && appliedControl) intent.applied=appliedControl;
    if (previous?.root!==root) {
      restore();
      const sheet=new CSSStyleSheet();
      // Clip siblings instead of removing them or changing their visibility.
      // Permission notices and the media selector must still see the real DOM.
      sheet.replaceSync(`
        html,body,body *:has([data-eroko-stage91]){
          transform:none!important;filter:none!important;perspective:none!important;
          contain:none!important;overflow:visible!important;clip-path:none!important;
          color:transparent!important;background:none!important;box-shadow:none!important;
          border-color:transparent!important;pointer-events:none!important
        }
        html,body{background:black!important;overflow:hidden!important;margin:0!important}
        html:not(:has([data-eroko-stage91])) body{clip-path:inset(100%)!important}
        html::before,html::after,body::before,body::after,
        body *:has([data-eroko-stage91])::before,body *:has([data-eroko-stage91])::after{content:none!important}
        :is(body,body *:has([data-eroko-stage91])) > :not([data-eroko-stage91]):not(:has([data-eroko-stage91])){
          clip-path:inset(100%)!important;pointer-events:none!important
        }
        [data-eroko-stage91]{
          position:fixed!important;top:50%!important;left:50%!important;
          transform:translate(-50%,-50%)!important;margin:0!important;padding:0!important;
          width:100vw!important;max-width:none!important;height:min(100dvh,56.25vw)!important;
          min-height:0!important;max-height:none!important;box-sizing:border-box!important;
          pointer-events:auto!important;background:black!important;color:white!important;
          z-index:2147483647!important
        }
        video[data-eroko-stage91],[data-eroko-stage91] video{object-fit:contain!important}
        [data-eroko-stage91] > video{
          position:absolute!important;inset:0!important;width:100%!important;height:100%!important;
          max-width:none!important;max-height:none!important
        }
        [data-eroko-transport91] > :is(.vjs-control-bar,.vjs-big-play-button,.vjs-poster){
          visibility:hidden!important;pointer-events:none!important
        }
        [data-eroko-picture91], [data-eroko-picture91] * {
          pointer-events:none!important;color:transparent!important;background-image:none!important;
          text-shadow:none!important;box-shadow:none!important
        }
        [data-eroko-picture91] :not(video):not(:has(video)){
          clip-path:inset(100%)!important
        }
        [data-eroko-picture91]::before,[data-eroko-picture91]::after,
        [data-eroko-picture91] *::before,[data-eroko-picture91] *::after {content:none!important}
        [data-eroko-picture91] video::-webkit-media-controls,
        video[data-eroko-picture91]::-webkit-media-controls {display:none!important}
      `);
      const controls=root instanceof HTMLVideoElement && !root.controls;
      if (controls) root.controls=true;
      root.setAttribute('data-eroko-stage91','');
      document.adoptedStyleSheets=[...document.adoptedStyleSheets,sheet];
      const events=new AbortController();
      // Listen in capture phase, before the site's ended handler replaces
      // either the URL or the video itself. A pause is never an end.
      root.addEventListener('ended',e=>{
        const v=e.target;
        if (!e.isTrusted || !(v instanceof HTMLVideoElement) || !v.ended || !v.currentSrc ||
            !v.played.length || v.duration>30 || !Number.isFinite(v.duration) ||
            v.closest('[hidden],[aria-hidden="true"],.hidden,.d-none') || !v.getClientRects().length) return;
        intent.finished=v.currentSrc;
        // A trusted tap may have started the clip. Its natural end is
        // permission to continue, unlike a tap that leaves it paused.
        intent.user=false;
      },{capture:true,signal:events.signal});
      for (const name of ['pointerdown','keydown','touchstart','click']) {
        root.addEventListener(name,e=>{ if (e.isTrusted) intent.user=true; },
          {capture:true,passive:true,signal:events.signal});
      }
      globalThis.__eroko91Stage={sheet,root,controls,inline:new Set(),events};
    }
    const stage=globalThis.__eroko91Stage;
    if (typeof cinema!=='undefined' && cinema) stage.cinema=true;
    const videos=root instanceof HTMLVideoElement ? [root] : Array.from(root.querySelectorAll('video'));
    for (const video of videos) if (!video.hasAttribute('playsinline')) {
      stage.inline.add(video);
      video.setAttribute('playsinline','');
    }
    const rect=root.getBoundingClientRect();
    if (getComputedStyle(root).position!=='fixed' || rect.width<1 || rect.height<1 ||
        rect.top < -2 || rect.bottom>innerHeight+2 || rect.left < -2 || rect.right>innerWidth+2)
      return duringSwap();
    // Only the displayed tech counts. Retired ad elements often retain
    // ended=true, a non-zero currentTime and even their last played range.
    const live=\#(activeTechs91);
    stage.tech=live.length===1 ? live[0] : null;
    if (!preroll && intent.finished && !intent.continued && !intent.user &&
        live.length===1 && live[0]===player && player.currentSrc && player.currentSrc!==intent.finished &&
        player.readyState>=1 && player.paused && player.currentTime===0 && !player.played.length) {
      intent.continued=true;
      intent.attempts=0;
      intent.control=null;
      intent.tap=null;
      intent.source=null;
      intent.next=0;
      intent.started=false;
    }
    for (const v of live) if (v.played.length || (!v.paused && v.currentTime>0)) {
      intent.started=true;
      intent.checked=v.currentSrc;
    }
    if (!preroll && player instanceof HTMLVideoElement && !intent.user && player.paused &&
        player.currentTime===0 && !player.ended && player.readyState>=1 && player.currentSrc &&
        player.duration>0 && Number.isFinite(player.duration) && !player.played.length &&
        intent.checked!==player.currentSrc) {
      intent.checked=player.currentSrc;
      return 'nativeCandidate';
    }
    if (intent.detailTap && live.length===1 && (live[0]===player || live[0]===breakPlayer))
      resumeAtZero(stage,live[0]);
    // The detail button already delivered the real gesture. A late response
    // still needs sampling, independently of the no-second-click rule.
    if (start && (intent.detailTap || intent.applied) && !intent.user && !intent.started &&
        !document.hidden && !preroll && live.length===1 && live[0]===player &&
        player.paused && !player.error && !player.readyState && !player.currentSrc &&
        !player.played.length) {
      stage.since ??= performance.now();
      const index=stage.checks||0;
      const schedule=intent.detailTap ? [0,100,260,520,950,1600,2600,4200,6500,8500] : [300,950,2400,4900,8500];
      if (performance.now()-stage.since >= schedule[index]) {
        stage.checks=index+1;
        stage.recheck=true;
        return 'nativeCandidate';
      }
      // After a real tap a completely empty surface has no transport to
      // expose. Keep the native loading cover and the reader's timeout.
      if (stage.cinema && intent.detailTap && !player.srcObject && !player.networkState)
        return 'waiting';
    }
    if (start && stage.cinema && intent.detailTap && !intent.started && !intent.user &&
        !preroll && !live.length && !player) return 'waiting';
    if (start && !intent.detailTap && !intent.user && !intent.started && !document.hidden && live.length<=1 &&
        (!live.length || live[0].paused || (!live[0].readyState && !live[0].currentTime))) {
      const v=live[0];
      // Don't race a pending metadata load: once play() advances the clock,
      // the native opening + feature check at zero is no longer possible.
      if (!preroll && v===player && v?.paused && !v.readyState && v.currentSrc &&
          v.networkState===HTMLMediaElement.NETWORK_LOADING) {
        intent.metadataUntil ??= performance.now()+500;
        if (performance.now()<intent.metadataUntil) return 'ready';
      }
      // A source-less tech may have already received play() while the site
      // was booting. A later control or actual source gets its own chance.
      const button=\#(playControl91);
      if (button && button!==intent.control && (intent.activations||0)<2) {
        intent.control=button;
        intent.activations=(intent.activations||0)+1;
        intent.next=performance.now()+550;
        return 'control';
      }
      // Some touch players attach their source in Video.js's component tap
      // handler. A DOM click can finish without starting source selection.
      if (button && button===intent.control && intent.tap!==button && performance.now()>=intent.next &&
          (!v || (v.paused && !v.readyState && !v.currentSrc && !v.error && !v.played.length))) {
        intent.tap=button;
        intent.next=performance.now()+650;
        return 'tap';
      }
      if (v && v.paused && intent.attempts<6) {
        const source=v.currentSrc || v.getAttribute('src');
        // Calling player.play() repeatedly on an empty Video.js tech just
        // queues more requests waiting for the very same loadstart.
        if (!source && !preroll && v===player && button && button===intent.tap &&
            intent.applied===2 && !v.readyState && !v.error && !v.played.length &&
            !v.networkState && !v.srcObject && !v.querySelector(':scope > source[src]')) {
          if (!intent.primed && performance.now()>=intent.next) {
            intent.primed=true;
            return 'prime';
          }
          if (intent.primed) return 'ready';
        }
        const changed=source && (source!==intent.source || v!==intent.tech);
        if (changed || performance.now()>=intent.next) {
          intent.tech=v;
          intent.source=source;
          intent.next=performance.now()+[350,700,1400,2000,3000,4000][intent.attempts++];
          return 'start';
        }
      }
    }
    return !preroll && player?.readyState>=2 && !player.paused && !player.ended ? 'playing' : 'ready';
    """#

  /// Only present native transport for a single short clip in the staged
  /// player. Leave timed source changes and ad-specific controls intact.
  static let transport91 = #"""
    if (location.href!==address) return null;
    const stage=globalThis.__eroko91Stage, intent=globalThis.__eroko91Intent;
    if (!stage || !intent) return null;
    const root=stage.root;
    const work=\#(VerifiedVideoPage.current91);
    const live=(root instanceof HTMLVideoElement ? [root] : Array.from(root.querySelectorAll('video'))).filter(v=>
      !v.ended && !v.closest('[hidden],[aria-hidden="true"],.hidden,.d-none') &&
      v.getClientRects().length && getComputedStyle(v).visibility==='visible');
    const v=live[0];
    const ownedBreak=work.breakPlayer===v && v && v.closest('video-js,.video-js')===root;
    // A rejected play() may leave Video.js with its own play button
    // hidden. Keep a real play control for this same, confirmed clip.
    const retryAtZero=v && intent.detailTap && intent.resumes>=2 && !intent.user &&
      intent.resumeTech===v && intent.resumeSource===v.currentSrc && v.currentTime===0 && !v.seeking;
    if (!work.preroll || (work.displayPlayer!==root && !ownedBreak) || live.length!==1 || !v.currentSrc || !v.readyState || v.error ||
        !(v.duration>0 && v.duration<=30) || !Number.isFinite(v.currentTime) ||
        document.fullscreenElement || document.webkitFullscreenElement || document.pictureInPictureElement ||
        v.webkitDisplayingFullscreen || v.webkitPresentationMode==='picture-in-picture' ||
        (!v.played.length && v.paused && (stage.transport!==v || stage.url!==v.currentSrc) && !retryAtZero)) {
      root.removeAttribute('data-eroko-transport91');
      root.removeAttribute('data-eroko-picture91');
      if (stage.restoreControls) { root.controls=true; stage.restoreControls=false; }
      stage.transport=null;
      return null;
    }
    if (action) {
      if (stage.transport!==v || stage.url!==v.currentSrc || document.hidden) return null;
      if (action==='pause' && !v.paused) { intent.user=true; v.pause(); }
      if (action==='play' && v.paused) {
        try {
          await Promise.race([v.play(),new Promise(resolve=>setTimeout(resolve,500))]);
          if (!v.paused) intent.user=false;
        } catch { return null; }
      }
    }
    stage.transport=v;
    stage.url=v.currentSrc;
    if (stage.cinema) root.setAttribute('data-eroko-picture91','');
    if (v===root && v.controls) { stage.restoreControls=true; v.controls=false; }
    root.setAttribute('data-eroko-transport91','');
    return [v.currentTime,v.duration,v.paused ? 1 : 0];
    """#

  // Never seek or synthesize an end event in the page. Some players only
  // announce the feature when their own pre-roll has naturally finished.
  // Only one side owns the audio while AVPlayer presents that same clip.
  static let mirror91 = #"""
    if (location.href!==address) return 'blocked';
    const s=globalThis.__eroko91Stage;
    if (!s) return 'missing';
    if (action==='end') { s.mirror?.close(); return 'closed'; }
    const work=\#(VerifiedVideoPage.work91Player);
    if (work.gate || !s.root.isConnected) return 'blocked';
    if (action==='begin') {
      const v=s.lead?.video, root=s.root;
      if (s.mirror || !v || s.transport!==v || s.url!==s.lead.url || !root.contains(v) ||
          v.currentSrc!==s.url || v.paused || v.ended || v.error || v.seeking || !v.readyState ||
          !(v.duration>0 && v.duration<=30) || document.hidden ||
          (work.player!==v && work.breakPlayer!==v)) return 'missing';
      const events=new AbortController(), volumes=new Map();
      const mute=n=>{
        if (!(n instanceof HTMLVideoElement) || !root.contains(n)) return;
        if (!volumes.has(n)) volumes.set(n,n.muted);
        if (!n.muted) n.muted=true;
      };
      for (const name of ['play','playing','volumechange','loadstart'])
        root.addEventListener(name,e=>mute(e.target),{capture:true,signal:events.signal});
      mute(v);
      s.mirror={v,url:v.currentSrc,close(){
        events.abort();
        for (const [n,muted] of volumes) n.muted=muted;
        delete s.mirror;
        delete s.lead;
      }};
    }
    const m=s.mirror;
    if (!m) return 'missing';
    const v=m.v;
    if (!s.root.contains(v) || v.currentSrc!==m.url || v.ended) return 'changed';
    if (v.error || !v.muted) return 'blocked';
    if (action==='pause' && !v.paused) v.pause();
    if (action==='play' && v.paused && !document.hidden) {
      try { await Promise.race([v.play(),new Promise(resolve=>setTimeout(resolve,400))]); }
      catch { return 'missing'; }
    }
    return v.paused ? 'paused' : 'running';
    """#

  public enum OpeningAction91: String, Sendable { case begin, poll, pause, play, end }
  public enum OpeningState91: String, Sendable { case running, paused, changed, blocked, missing, closed }
  public static func mirror91(in view: WKWebView, session: SiteDocumentSession, work: String,
                              action: OpeningAction91) async throws -> OpeningState91 {
    let address = "https://91porn.com/view_video.php?viewkey=" + work
    func current() -> Bool {
      session.active() && session.allows(address: address) && view.url?.absoluteString == address &&
        !view.isLoading && !view.configuration.websiteDataStore.isPersistent
    }
    guard current(), VerifiedVideoPage.work(source: "porn91", address: address) == work,
          let value = try await view.callAsyncJavaScript(mirror91,
            arguments: ["address": address, "action": action.rawValue], in: nil, contentWorld: .defaultClient) as? String,
          current(), let result = OpeningState91(rawValue: value) else { return .blocked }
    return result
  }

  public struct Transport91: Equatable, Sendable {
    public let elapsed, duration: Double
    public let paused: Bool
    public init(elapsed: Double, duration: Double, paused: Bool) {
      self.elapsed = elapsed
      self.duration = duration
      self.paused = paused
    }
  }

  public static func transport91(in view: WKWebView, session: SiteDocumentSession, work: String,
                                 pause: Bool? = nil) async throws -> Transport91? {
    let address = "https://91porn.com/view_video.php?viewkey=" + work
    func current() -> Bool {
      !Task.isCancelled && session.active() && session.allows(address: address) &&
        view.url?.absoluteString == address && !view.isLoading && !view.configuration.websiteDataStore.isPersistent
    }
    guard VerifiedVideoPage.work(source: "porn91", address: address) == work, current(),
          let values = try await view.callAsyncJavaScript(transport91,
            arguments: ["address": address, "action": pause.map { $0 ? "pause" : "play" } ?? ""],
            in: nil, contentWorld: .defaultClient) as? [Double],
          current(), values.count == 3, values[0].isFinite, values[1] > 0, values[1] <= 30 else { return nil }
    return Transport91(elapsed: min(max(0, values[0]), values[1]), duration: values[1], paused: values[2] == 1)
  }

  // Use the current player's public play action, leaving pre-roll and source
  // changes to the site. Don't wait indefinitely for a play promise.
  static let start91 = #"""
    if (location.href !== address || document.hidden) return false;
    const nodes=document.querySelectorAll('[data-eroko-stage91]');
    if (nodes.length!==1) return false;
    const root=nodes[0], rect=root.getBoundingClientRect();
    if (!rect.width || !rect.height || getComputedStyle(root).position!=='fixed') return false;
    const videos=\#(activeTechs91);
    if (videos.length>1 || videos.some(v=>v.played.length || (!v.paused && (v.readyState || v.currentTime)))) return false;
    try {
      const player=root.player || (root.id && (window.videojs?.getPlayer?.(root.id) ||
        window.videojs?.getPlayers?.()?.[root.id]));
      if (typeof useControl!=='undefined' && useControl) {
        const button=\#(playControl91);
        if (!button) return false;
        if (typeof useTap!=='undefined' && useTap) {
          if (videos.some(v=>!v.paused || v.currentSrc || v.readyState || v.error)) return false;
          if (player && player.el?.()===root && !player.isDisposed?.()) {
            const control=player.bigPlayButton || player.getChild?.('BigPlayButton');
            if (control?.el?.()===button && typeof control.trigger==='function') {
              control.trigger('tap');
              return true;
            }
          }
          // Plain buttons may have attached their click listener late.
        }
        button.click();
        return true;
      }
      if (!videos.length || !videos[0].paused) return false;
      let request;
      if (player && player.el?.()===root && !player.isDisposed?.() && typeof player.play==='function') {
        request=player.play();
      } else if ((videos[0].currentSrc || videos[0].getAttribute('src') ||
                  videos[0].querySelector(':scope > source[src]')) &&
                 !videos[0].closest('.vjs-ad-container,.advertisement,[data-ad]')) {
        // WebKit can leave a source-less play() pending with paused=false
        // forever, preventing the site's eventual startup control from working.
        request=videos[0].play();
      } else { return false; }
      return await Promise.race([
        Promise.resolve(request).then(()=>true,()=>false),
        new Promise(resolve=>setTimeout(()=>resolve(false),500))
      ]);
    } catch { return false; }
    """#

  // Only after the site's Play control left a single empty tech. Some
  // integrations install the source from the media element's first play
  // event. A source replacement can reject play() with AbortError even
  // though playback succeeded, so observe the actual element instead.
  static let prime91 = #"""
    if (location.href!==address || document.hidden) return null;
    const work=\#(VerifiedVideoPage.work91Player);
    const root=work.displayPlayer, v=work.player;
    if (!root?.matches('[data-eroko-stage91]') || !(v instanceof HTMLVideoElement) ||
        work.gate || work.preroll || !v.paused || document.fullscreenElement ||
        document.webkitFullscreenElement || document.pictureInPictureElement ||
        v.webkitDisplayingFullscreen || v.webkitPresentationMode==='picture-in-picture') return null;
    const live=\#(activeTechs91);
    if (live.length!==1 || live[0]!==v || !\#(playControl91)) return null;
    const api=root.player || (root.id && (window.videojs?.getPlayer?.(root.id) ||
      window.videojs?.getPlayers?.()?.[root.id]));
    const same=()=>root.isConnected && root.hasAttribute('data-eroko-stage91') &&
      location.href===address && api?.el?.()===root && !api.isDisposed?.() && api.tech?.(true)?.el?.()===v;
    const empty=()=>!v.currentSrc && !v.srcObject && !v.getAttribute('src') &&
      !v.querySelector(':scope > source[src]') && !v.readyState && !v.networkState &&
      !v.currentTime && !v.played.length && !v.error && !v.ended && !v.seeking;
    if (!same() || !empty() || typeof api.hasStarted!=='function' || api.hasStarted() ||
        root.classList.contains('vjs-waiting') || api.currentSrc?.() || api.src?.() ||
        api.ads?.isInAdMode?.() || api.ads?.inAdBreak?.()) return null;
    const events=new AbortController();
    let touched=false;
    for (const name of ['pointerdown','keydown','touchstart','click']) {
      root.addEventListener(name,e=>{if(e.isTrusted) touched=true},
        {capture:true,passive:true,signal:events.signal});
    }
    try {
      v.play().catch(()=>{});
      await new Promise(done=>setTimeout(done,450));
      if (touched || !same()) return null;
      if (!empty() || root.matches('.vjs-ad-playing,.vjs-ad-loading,.vjs-ad-resuming') ||
          api.currentSrc?.() || api.src?.()) return null;
      // Cancel only our still-empty play. Otherwise WebKit can leave the
      // pending request and Video.js spinner hiding the real Play control.
      if (!v.paused) v.pause();
      if (api.hasStarted()) api.hasStarted(false);
      root.classList.remove('vjs-waiting');
      return null;
    } finally { events.abort(); }
    """#

  public static func stage91(in view: WKWebView, session: SiteDocumentSession, work: String,
                             start: Bool, original: Bool = false, cinema: Bool = false,
                             isCurrent: @MainActor () -> Bool) async throws -> Stage91 {
    let address = "https://91porn.com/view_video.php?viewkey=" + work
    func current() -> Bool {
      !Task.isCancelled && isCurrent() && session.active() && session.allows(address: address) &&
        view.url?.absoluteString == address && !view.configuration.websiteDataStore.isPersistent
    }
    guard VerifiedVideoPage.work(source: "porn91", address: address) == work, current() else { return .blocked }
    if view.isLoading { return .waiting }
    guard let result = try await view.callAsyncJavaScript(inline91,
            arguments: ["address": address, "start": start, "original": original, "cinema": cinema],
            in: nil, contentWorld: .defaultClient) as? String, current() else { return .blocked }
    if view.isLoading { return .waiting }
    guard ["start","control","tap","prime"].contains(result), start, !original else { return Stage91(rawValue: result) ?? .blocked }
    var feedback: [String: Any] = ["address":address, "start":false, "original":false, "cinema":cinema]
    if result == "prime" {
      _ = try? await view.callAsyncJavaScript(prime91, arguments: ["address": address],
                                              in: nil, contentWorld: .page)
    } else {
      let accepted = try await view.callAsyncJavaScript(start91, arguments: [
        "address": address, "useControl": result != "start", "useTap": result == "tap"
      ], in: nil, contentWorld: .page) as? Bool
      guard accepted == true else { return current() ? .ready : .blocked }
      feedback["appliedControl"] = result == "tap" ? 2 : result == "control" ? 1 : 0
    }
    guard current() else { return .blocked }
    if view.isLoading { return .waiting }
    // Recheck the actual element. A resolved play() can precede replacement
    // of the tech, and must never permanently suppress a later attempt.
    let state = try await view.callAsyncJavaScript(inline91, arguments: feedback,
      in:nil, contentWorld:.defaultClient) as? String
    return current() ? Stage91(rawValue: state ?? "") ?? .ready : .blocked
  }
}
