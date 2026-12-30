import Foundation
import WebKit

extension VerifiedSiteSession {
  /// Only installed on the detail ticket or on the single-work inline player.
  /// Only observe the site's own response. Never issue a request or record
  /// request data. The candidate exists only for this document.
  public static func installPlayback91(in configuration: WKWebViewConfiguration, address: String) {
    guard let work = VerifiedVideoPage.work(source: "porn91", address: address),
          address == "https://91porn.com/view_video.php?viewkey=" + work else { return }
    let script = #"""
      (() => {
        const address='\#(address)', endpoint='https://91porn.com/vlk.php';
        if (location.href!==address || window!==window.top) return;
        let serial=0, value='';
        const matches=(method,url)=>{
          try {
            return location.href===address && String(method).toUpperCase()==='POST' &&
              new URL(url,document.baseURI).href===endpoint;
          } catch { return false; }
        };
        function begin() {
          value='';
          return ++serial;
        }
        function complete(id,body) {
          if (id!==serial || location.href!==address) return;
          try {
            if (typeof body==='string') {
              if (body.length>16384) return;
              body=JSON.parse(body);
            }
            if (!body || typeof body!=='object' || Array.isArray(body) || body.error ||
                body.success===false || body.ok===false || body.preview || body.ad ||
                typeof body.u!=='string' || body.u.length>4096 || !/^https:\/\//i.test(body.u)) return;
            value=body.u;
          } catch {}
        }
        // This is an untrusted declaration, never proof that media is playing.
        Object.defineProperty(window,'__eroko91Response',{value:()=>location.href===address ? value : ''});
        window.addEventListener('pagehide',()=>{ ++serial; value=''; });
        const fetch=window.fetch;
        window.fetch=function(input,init) {
          const result=fetch.apply(this,arguments);
          if (!matches(init?.method ?? input?.method,input instanceof Request ? input.url : input)) return result;
          const id=begin();
          result.then(r=>{
            if (r.status!==200 || r.redirected || r.url!==endpoint ||
                Number(r.headers.get('Content-Length'))>16384) return null;
            return r.clone().text();
          }).then(body=>complete(id,body)).catch(()=>complete(id,null));
          return result;
        };
        const proto=XMLHttpRequest.prototype, open=proto.open, send=proto.send;
        const observed=new WeakSet();
        proto.open=function(method,url) {
          const result=open.apply(this,arguments);
          if (matches(method,url)) observed.add(this); else observed.delete(this);
          return result;
        };
        proto.send=function() {
          if (!observed.delete(this)) return send.apply(this,arguments);
          const id=begin();
          const finish=()=>{
            const valid=this.status===200 && this.responseURL===endpoint &&
              ['','text','json'].includes(this.responseType);
            complete(id,valid ? this.response : null);
          };
          this.addEventListener('loadend',finish,{once:true});
          try { return send.apply(this,arguments); }
          catch (error) { this.removeEventListener('loadend',finish); complete(id,null); throw error; }
        };
      })();
      """#
    configuration.userContentController.addUserScript(
      WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
  }
}

/// Video.js can replace an HLS URL with a document-local blob. Ask only the
/// already initialized player for its current sources. The document never
/// gets a message handler, app data or a persistent script.
@MainActor enum Rendered91Player {
  private static let locate = #"""
    if (location.href !== address) return -1;
    const video = \#(VerifiedVideoPage.player91);
    if (!video) return -1;
    globalThis.__eroko91Declared?.delete(video);
    globalThis.__eroko91Sources?.delete(video);
    globalThis.__eroko91Pending = video;
    return Array.from(document.querySelectorAll('video')).indexOf(video);
    """#

  private static let read = #"""
    if (location.href !== address) return [];
    const video = document.querySelectorAll('video')[index], shell = video?.parentElement;
    // locate and associate both require the same unique content element.
    // A hidden ad layer may still have a separate video attached here.
    if (!video) return [];
    const sources=[];
    const response=window.__eroko91Response?.();
    if (typeof response==='string' && response && response.length<=4096)
      sources.push({src:response,type:'',origin:'response',role:'main',duration:''});
    if (!shell?.matches('video-js,.video-js')) return sources;
    const player = shell.player || (shell.id && (window.videojs?.getPlayer?.(shell.id) ||
      window.videojs?.getPlayers?.()?.[shell.id]));
    if (!player) return sources;
    if (player.isDisposed?.() || player.el?.() !== shell) return [];
    const tech = typeof player.tech === 'function' ? player.tech(true)?.el?.() : null;
    if (tech && tech !== video) return 'PREROLL';
    const ads = player.ads;
    if (ads && ['isInAdMode','inAdBreak','isWaitingForAdBreak','isContentResuming']
        .some(name => typeof ads[name] === 'function' && ads[name]() === true)) return 'PREROLL';
    const isAd = s=>s?.ad===true || s?.isAd===true || s?.preroll===true || /^(?:ad|preroll)$/i.test(s?.role);
    function add(source, origin, mediaDuration) {
      if (!source) return;
      if (typeof source==='string') source={src:source};
      const {src, type} = source;
      if (typeof src !== 'string' || src.length > 4096 || !src || /^blob:|^data:/i.test(src)) return;
      const excluded=isAd(source) || source.hidden===true || source.preview===true || source.isPreview===true ||
        /^(?:trailer|preview|teaser)$/i.test(source.role);
      const role=excluded ? 'excluded' : /^(?:main|content|feature)$/i.test(source.role) ? 'main' : '';
      const seconds=source.duration ?? mediaDuration;
      const duration=typeof seconds==='number' && Number.isFinite(seconds) && seconds>0 && seconds<360000 ? String(seconds) : '';
      sources.push({src, type:typeof type==='string' && type.length<=128 ? type : '', origin, role, duration});
    }
    const current=player.currentSource?.();
    if (isAd(current)) return 'PREROLL';
    add(current,'current');
    const list = player.currentSources?.();
    if (Array.isArray(list)) for (const item of list.slice(0,8)) add(item,'list');
    if (!sources.some(s=>s.origin==='current'))
      add({src:player.currentSrc?.(), type:player.currentType?.()},'current');
    // Video.js may remove the original <source> during setup. getMedia()
    // describes the current item, unlike a playlist or the player's startup
    // options. Preserve its provenance so it cannot claim to be playing.
    let media;
    try { media=player.getMedia?.(); } catch {}
    if (isAd(media)) return 'PREROLL';
    // Video.js getMedia() uses src (a string, source object or array).
    // Some integrations instead supply sources. Neither is proof of playback.
    if (media && media.hidden!==true && !media.preview && !media.isPreview &&
        !/^(?:trailer|preview|teaser)$/i.test(media.role)) {
      const items=[media.src,media.sources].flat().filter(Boolean);
      if (items.length<=8) for (const item of items) {
        add(typeof item==='string' ? {src:item,type:media.type} : item,'media',media.duration);
      }
    }
    return sources;
    """#

  private static let associate = #"""
    const previous = globalThis.__eroko91Pending;
    delete globalThis.__eroko91Pending;
    if (location.href !== address || !previous || document.querySelectorAll('video')[index] !== previous ||
        previous !== \#(VerifiedVideoPage.player91)) return false;
    // The same isolated-world allowlist checks these candidates and DOM URLs.
    globalThis.__eroko91Sources ??= new WeakMap();
    globalThis.__eroko91Ads ??= new WeakSet();
    if (ad) globalThis.__eroko91Ads.add(previous);
    else globalThis.__eroko91Ads.delete(previous);
    const stage=globalThis.__eroko91Stage, intent=globalThis.__eroko91Intent;
    const activated=stage?.tech===previous && stage.root.contains(previous) &&
      (intent?.detailTap || intent?.applied || intent?.started) && !intent.user;
    globalThis.__eroko91Sources.set(previous, sources.filter(s=>
      (s.origin==='current' || s.origin==='list') && s.role!=='excluded').slice(0,8));
    globalThis.__eroko91Declared ??= new WeakMap();
    globalThis.__eroko91Declared.set(previous, sources.filter(s=>s.origin!=='response' || activated));
    return true;
    """#

  static func sample(in view: WKWebView, url: URL) async throws {
    let address = url.absoluteString
    guard VerifiedVideoPage.work(source: "porn91", address: address) != nil, view.url == url,
          let index = try await view.callAsyncJavaScript(locate, arguments: ["address": address],
            in: nil, contentWorld: .defaultClient) as? Int, (0..<100).contains(index), view.url == url,
          let result = try await view.callAsyncJavaScript(read, arguments: ["address": address, "index": index],
            in: nil, contentWorld: .page), view.url == url else { return }
    let ad = result as? String == "PREROLL"
    guard let sources = ad ? [] : result as? [[String: String]], sources.count <= 18,
          sources.allSatisfy({ $0.count == 5 && ($0["src"]?.utf16.count ?? 4097) <= 4096 &&
            ($0["type"]?.utf16.count ?? 129) <= 128 && ($0["duration"]?.utf16.count ?? 33) <= 32 &&
            ["current", "list", "media", "response"].contains($0["origin"] ?? "-") &&
            ["", "main", "excluded"].contains($0["role"] ?? "-") }) else { return }
    _ = try await view.callAsyncJavaScript(associate,
      arguments: ["address": address, "index": index, "sources": sources, "ad": ad], in: nil, contentWorld: .defaultClient)
  }
}
