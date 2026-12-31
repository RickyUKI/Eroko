import Foundation

/// The verification window is privileged. Only explicitly public routes can
/// export a fresh, inert representation to the existing source parser.
/// Neither the source nor the page can supply the script or its selectors.
enum VerifiedVideoPage {
  private static let hosts = [
    "hanime1": "hanime1.me", "jable": "jable.tv", "missav": "missav.ai",
    "hentaihaven": "hentaihaven.xxx", "iwara": "api.iwara.tv", "spankbang": "spankbang.com",
    "porn91": "91porn.com", "koreanbj_recording": "ww1.koreanbj.club",
    "av123": "123av.com", "tikporn": "tik.porn", "ixxx": "www.ixxx.com",
    "literotica_audio": "www.literotica.com"
  ]

  private static func route(_ source: String, _ address: String) -> URLComponents? {
    guard let host = hosts[source], address.utf8.count <= 8192,
          address.hasPrefix("https://" + host + "/"),
          let parts = URLComponents(string: address), parts.string == address,
          parts.host == host, parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
          !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
          parts.percentEncodedPath.range(of: #"%(?:2f|5c|3f|23|25|0[0-9a-f]|1[0-9a-f]|7f)"#,
                                         options: [.regularExpression, .caseInsensitive]) == nil
    else { return nil }
    return parts
  }

  static func isList(source: String, address: String) -> Bool {
    guard let url = route(source, address) else { return false }
    let path = url.percentEncodedPath
    let query = url.queryItems ?? []
    func keys(_ allowed: Set<String>) -> Bool {
      var seen = Set<String>()
      return query.count <= 32 && query.allSatisfy { item in
        guard allowed.contains(item.name), let value = item.value, value.utf8.count <= 1024,
              item.name == "tags[]" || seen.insert(item.name).inserted else { return false }
        if item.name == "page" { return matches(value, #"[0-9]{1,8}"#) }
        return true
      }
    }
    switch source {
    case "hanime1":
      return path == "/search" && keys(["genre", "sort", "query", "tags[]", "page"])
    case "jable":
      if matches(path, #"/hot/(?:[1-9][0-9]{0,7}/)?"#) {
        return keys(["sort_by"]) && ["video_viewed_week", "video_viewed_today", "video_viewed_month"]
          .contains(query.first?.value ?? "")
      }
      return url.query == nil && matches(path, #"/(?:latest-updates|new-release|(?:categories|tags|models|search)/[a-zA-Z0-9%+_.~-]+)/(?:[1-9][0-9]{0,7}/)?"#)
    case "missav":
      return keys(["page","sort"]) && matches(path, #"/(?:dm[0-9]*/)?cn/(?:today-hot|weekly-hot|new|release|(?:genres|actresses|makers|series|directors|labels|search)/[a-zA-Z0-9%+_.~-]+)"#)
    case "hentaihaven":
      return path == "/api/manga/" && keys(["trending_period","search","per_page","page"]) && !query.isEmpty
    case "iwara":
      return (path == "/videos" && keys(["sort","page","limit"])) ||
        (path == "/search" && keys(["type","query","page","limit"]) && query.contains { $0.name == "type" && $0.value == "videos" })
    case "spankbang":
      return url.query == nil && (path == "/" || matches(path, #"/(?:s|trending_videos)/[a-zA-Z0-9%+_-]+(?:/[0-9]+)?/?"#))
    case "porn91":
      return (path == "/v.php" && keys(["category","viewtype","page","m"])) ||
        (path == "/search_result.php" && keys(["search_type","search_id","page"]) &&
         query.contains { $0.name == "search_type" && $0.value == "search_videos" })
    case "koreanbj_recording":
      return matches(path, #"/(?:page/[1-9][0-9]{0,7}/)?"#) && keys(["s","filter","paged"])
    case "literotica_audio":
      return matches(path, #"/top/audio/(?:top-rated|most-read)/audio-39"#) && keys(["period","page"])
    case "av123", "tikporn", "ixxx":
      return VerifiedShortVideo.isList(source: source, address: address)
    default: return false
    }
  }

  private static func matches(_ value: String, _ pattern: String) -> Bool {
    value.range(of: "\\A(?:" + pattern + ")\\z", options: .regularExpression) != nil
  }

  static func work(source: String, address: String) -> String? {
    guard let url = route(source, address) else { return nil }
    let path = url.percentEncodedPath
    if ["av123", "tikporn"].contains(source) {
      return VerifiedShortVideo.work(source: source, address: address)
    }
    if source == "hanime1" || source == "porn91" {
      let anime = source == "hanime1"
      guard path == (anime ? "/watch" : "/view_video.php"), let query = url.percentEncodedQuery,
            matches(query, anime ? #"v=[0-9]{1,12}"# : #"viewkey=[a-zA-Z0-9]{5,64}"#) else { return nil }
      return String(query.split(separator: "=")[1])
    }
    guard url.query == nil else { return nil }
    switch source {
    case "jable": guard matches(path, #"/videos/[a-z0-9][a-z0-9-]{1,120}/"#) else { return nil }
    case "hentaihaven": guard matches(path, #"/watch/[a-z0-9-]{1,240}/"#) else { return nil }
    case "iwara": guard matches(path, #"/video/[a-zA-Z0-9]{8,32}"#) else { return nil }
    case "literotica_audio": guard matches(path, #"/s/[a-z0-9][a-z0-9-]{0,220}"#) else { return nil }
    case "missav":
      guard matches(path, #"/cn/[a-z0-9][a-z0-9-]{1,120}"#),
            !["new","release","today-hot","weekly-hot","login","search","account","settings","register","profile"]
              .contains(String(path.dropFirst(4))) else { return nil }
    case "spankbang":
      guard matches(path, #"/[a-z0-9]{1,12}/video/[a-zA-Z0-9%_+-]{1,240}"#) else { return nil }
      return String(path.dropFirst()).replacingOccurrences(of: "/video/", with: "/")
    case "koreanbj_recording": guard matches(path, #"/video/[a-zA-Z0-9%_~.-]{1,220}/"#) else { return nil }
    default: return nil
    }
    return path.split(separator: "/").last.map(String.init)
  }

  static func script(source: String, detail: Bool) -> String {
    if source == "iwara" || (source == "hentaihaven" && !detail) {
      return VerifiedPublicAPI.script(source: source, detail: detail)
    }
    if source == "tikporn" || source == "av123" || source == "ixxx" {
      return VerifiedListing.common + "\n" + VerifiedShortVideo.script(source: source, detail: detail)
    }
    // Only the fixed route names above can reach this dispatch.
    guard hosts[source] != nil else { return "return null" }
    return VerifiedListing.common + "\nconst site = '\(source)';\n" + helpers + "\n" + cards +
      (detail ? "\n" + metadata : "\nreturn list();")
  }

  private static let helpers = #"""
    const query = (s, node = document) => node?.querySelector(s);
    const nodes = (s, node = document, max = 100) => Array.from(node.querySelectorAll(s)).slice(0, max);
    const safe = n => n && !n.closest('form,[contenteditable],[hidden],template,iframe');
    const text = (n, max=2048) => {
      if (!safe(n) || query('input,textarea,select,script,style,iframe,[contenteditable]',n)) return '';
      const s = (n.innerText || '').trim();
      return s.length <= max ? s : '';
    };
    const attr = (n, key) => safe(n) ? (n.getAttribute(key) || '').trim() : '';
    const local = n => {
      const u=link(attr(n,'href'));
      return u?.origin === location.origin ? u : null;
    };
    const meta = key => query('meta[property="og:'+key+'"]',document.head)?.getAttribute('content') || '';
    const tag = (name, value) => value ? '<'+name+'>'+escape(value)+'</'+name.split(' ')[0]+'>' : '';
    const anchor = (path, label) => '<a href="'+escape(path)+'">'+escape(label)+'</a>';
    const poster = img => coverURL(safe(img) ? img : null, meta('image'))?.href || '';
    const image = url => '<meta property="og:image" content="'+escape(url)+'">';
    const media = (raw, pattern) => {
      if (!raw || /[\x00-\x20<>"'\\]/.test(raw)) return '';
      const u=link(raw);
      return u && pattern.test(u.pathname) ? u.href : '';
    };
    """#

  private static let cards = #"""
    function list(related=false) {
      const selectors = {hanime1:'a[href*="watch?v="]', jable:'.video-img-box', missav:'.thumbnail',
        literotica_audio:'a[href*="/s/"]',
        spankbang:'[data-testid="video-item"] a[href*="/video/"], a[data-testid="video-item"][href*="/video/"], .video-item a[href*="/video/"]',
        porn91:'.well', koreanbj_recording:'article.loop-video'};
      if (!selectors[site]) return null;
      let html = '', playlist = '';
      for (const box of nodes(selectors[site], document, related ? 32 : 120)) {
        if (!safe(box)) continue;
        const a = box.matches('a') ? box : query(site==='jable'?'.detail a[href]':site==='missav'?'a.text-secondary[href]':
          site==='porn91'?'a[href*="view_video.php"]':'a[href*="/video/"]',box) || query('a[href]',box);
        const u=local(a), img=query(site==='jable'?'.img-box img':'img',box);
        if (!u) continue;
        if (site==='literotica_audio') {
          const row=a.closest('[typeof="CreativeWork"],article,li,[class*="_item_"],[class*="story"]') || a.parentElement;
          const title=text(a);
          if (!title || !/^\/s\/[a-z0-9][a-z0-9-]{0,220}\/?$/.test(u.pathname) ||
              !query('a[href*="/c/audio-sex-stories"]',row)) continue;
          html+='<article>'+anchor(u.pathname,title)+anchor('/c/audio-sex-stories','Audio')+
            tag('span property="author"',text(query('[property~="author"],a[href*="/authors/"]',row),256))+'</article>';
          if (html.length>220000) break;
          continue;
        }
        if (!safe(img)) continue;
        const cover=coverURL(img);
        if (!cover) continue;
        const src=escape(cover.href);
        const title=text(query('.home-rows-videos-title,.card-mobile-title,.title,.video-title,.entry-header',box)) ||
          text(a) || attr(img,'alt') || attr(a,'title') || attr(img,'title') || attr(a,'aria-label');
        if (!title || title.length > 2048) continue;
        const name=escape(title), path=u.pathname;
        if (site==='hanime1' && path==='/watch' && /^\d{1,12}$/.test(u.searchParams.get('v')||'')) {
          const url='/watch?v='+u.searchParams.get('v');
          const card='<a href="'+url+'"><img src="'+src+'" alt="'+name+'"><span class="title">'+name+
            '</span>'+tag('span class="duration"',text(query('.duration,.card-mobile-duration',box),16))+'</a>';
          if (related && box.closest('#playlist-scroll')) playlist+=card; else html+=card;
        } else if (site==='jable' && /^\/videos\/[a-z0-9][a-z0-9-]{1,120}\/$/.test(path)) {
          html+='<div class="video-img-box"><div class="img-box"><img src="'+src+'"></div><div class="detail">'+
            anchor(u.origin+path,title)+'</div>'+tag('span class="label"',text(query('.label',box),32))+'</div>';
        } else if (site==='missav' && /^\/(?:dm\d*\/)?(?:cn\/)?[a-z0-9][a-z0-9-]{1,120}$/.test(path)) {
          html+='<div class="thumbnail"><img src="'+src+'">'+anchor(u.origin+path,title)+'</div>';
        } else if (site==='spankbang' && /^\/[a-z0-9]{1,12}\/video\/[a-z0-9%_+-]{1,240}\/?$/i.test(path)) {
          html+='<a data-testid="video-item" href="'+escape(path)+'"><img src="'+src+'" alt="'+name+'"></a>';
        } else if (site==='porn91' && path==='/view_video.php' && /^[a-z0-9]{5,64}$/i.test(u.searchParams.get('viewkey')||'')) {
          const video=/playvthumb_(\d+)/.exec(query('[id^="playvthumb_"]',box)?.id||'');
          const thumb=/\/thumb\/(\d+)\./.exec(cover.pathname);
          if (video && thumb && video[1]!==thumb[1]) continue;
          html+='<div class="well">'+anchor(path+'?viewkey='+u.searchParams.get('viewkey'),title)+'<img src="'+src+'"></div>';
        } else if (site==='koreanbj_recording' && /^\/video\/[a-z0-9%_~.-]+\/$/i.test(path)) {
          html+='<article class="loop-video"><a href="'+escape(path)+'" title="'+name+'"></a><div class="post-thumbnail"><img src="'+src+'"></div></article>';
        }
        if(html.length > (related?49152:220000)) break;
      }
      if (playlist) html+='<div id="playlist-scroll">'+playlist+'</div>';
      if (!html || related) return html || null;
      if (site==='koreanbj_recording') {
        if (!/korean\s*bj/i.test(document.title)) return null;
        return '<title>Korean BJ</title>'+html+(query('link[rel="next"],.pagination a.next')?'<link rel="next">':'');
      }
      html+='<div class="pagination">';
      for (const a of nodes('.pagination a[href],a.page-link[href],a[href*="page="],a[href*="/trending_videos/"],a[href^="/s/"]')) {
        const u=local(a); if (!u) continue;
        const p=u.searchParams.get('page');
        if (site==='jable') {
          const m=/\/(\d{1,8})\/$/.exec(u.pathname);
          if (m) html+=anchor('/hot/'+m[1]+'/',m[1]);
        } else if (site==='spankbang' && /^\/(?:trending_videos|s)\/[a-z0-9%+_/-]+$/i.test(u.pathname) && /^\d+$/.test(text(a,8))) {
          html+=anchor(u.pathname,text(a,8));
        } else if (/^[1-9]\d{0,7}$/.test(p||'')) {
          const href=new URL(expected); href.searchParams.set('page',p);
          html+='<a class="page-link" href="'+escape(href.href)+'">'+p+'</a>';
        }
      }
      return html+'</div>';
    }
    """#

  // Both the normal browser read and the verification window must identify
  // the same player. Keep this DOM inspection in WebKit's isolated world.
  static let work91Player = #"""
    (() => {
      const outside='form,[contenteditable],.modal,.comment-body,.comments,.thumbnail,.well a,.video-item,aside,.related,#related,.related-videos,.recommendations,.recommended,#recommendations,nav,footer';
      const adLayer='.ad,.ads,.advert,.preroll,.advertisement,[data-ad],.vjs-ad-container';
      const adState='.vjs-ad-playing,.vjs-ad-loading,.vjs-ad-resuming';
      const excluded=outside+','+adLayer+','+adState;
      const hidden='[hidden],[aria-hidden="true"],.hidden,.d-none,template,iframe';
      const visible=n=>{
        if (!n || n.closest(hidden)) return false;
        for (let parent=n; parent; parent=parent.parentElement) {
          const style=getComputedStyle(parent);
          if (style.display==='none' || style.visibility==='hidden' || Number(style.opacity)===0) return false;
        }
        return true;
      };
      const all=(selector,root=document)=>Array.from(root.querySelectorAll(selector)).slice(0,101);
      const publicNode=n=>visible(n) && !n.closest(excluded);
      const inWork=n=>publicNode(n) && !n.closest('#v_desc');
      const gateArea='main,[role=main],#videodetails,#player_one,.video-container';
      const isGate=n=>{
        if (!visible(n)) return false;
        if (n.matches('#challenge-form,#challenge-stage,#cf-challenge-running')) return true;
        if (n.matches('input[type=password]')) return n.getClientRects().length>0;
        if (n.closest('.comment-body,.comments,.thumbnail,.video-item,aside,#v_desc,.related,nav,footer')) return false;
        const message=n.matches(gateArea) ?
          Array.from(n.childNodes).filter(c=>c.nodeType===3).map(c=>c.textContent).join(' ') : (n.childElementCount ? n.innerText : n.textContent).trim();
        return /(?:[请請]先|需要|必[须須])登[录錄陆入]|(?:观看|觀看|每日|今天|播放).{0,12}(?:上限|限制|[额額]度)|(?:视频|影片|視頻)(?:已被|已|被)?(?:刪除|删除|移除|下架|不存在)|请确认您已满|請確認您已滿|at least 18 years|please (?:log|sign) in|(?:daily|viewing) limit|guests can watch videos/i.test(message) ||
          /(?:付[费費]|[购購][买買]|[会會][员員]|VIP).{0,8}(?:[观觀]看|播放|[专專]享)|(?:[请請]先|需要|必[须須])(?:付[费費]|[购購][买買])|members? only|payment required|subscribe to watch/i.test(message);
      };
      if (document.querySelector('.e404,#cf-error-details,#av-wrapper') ||
          all('input[type=password],#challenge-form,#challenge-stage,#cf-challenge-running,.alert,[role=alert],.alert-danger,.alert-warning,.paywall,[data-paywall]').some(n=>isGate(n) ||
            (n.matches('.paywall,[data-paywall]') && visible(n))) ||
          all(gateArea+',:is('+gateArea+') > p').some(isGate))
        return {gate:true};
      const candidates=all('video,video-js');
      if (candidates.length>100) return {};
      const mainSelector='#videodetails,#vid,#player,#player_one,#vid_html5_api,#player_html5_api,#player_one_html5_api';
      const unrelated='#v_desc,a,[inert],[data-preview],.preview,.trailer';
      const shellFor=n=>n.closest('video-js,.video-js') || n;
      // Count eligible content elements rather than every video inside
      // Video.js. A retired ad tech can stay attached for the whole movie.
      const eligible=candidates.filter(n=>{
        if (n.querySelector('video') || n.closest(hidden+','+outside+','+adLayer+','+unrelated)) return false;
        const root=n.parentElement;
        if (!(n instanceof HTMLVideoElement) || !root?.matches('.video-js,video-js')) return visible(n);
        // The tech alone can be transparent while its shell stays visible.
        return visible(root) && getComputedStyle(n).display!=='none';
      });
      // Video.js can keep the previous tech attached after an ad break.
      // A lone transparent tech is valid during startup. Only retire a
      // sibling when its own shell now has a visible, live replacement.
      const videos=eligible.filter(n=>{
        const shell=shellFor(n);
        if (shell===n || !(n instanceof HTMLVideoElement) ||
            (!n.ended && getComputedStyle(n).visibility!=='hidden')) return true;
        return !eligible.some(other=>other!==n && shellFor(other)===shell &&
          other instanceof HTMLVideoElement && other.currentSrc && other.readyState>=1 &&
          !other.ended && visible(other));
      });
      const primary=videos.filter(n=>n.closest(mainSelector));
      const ogTitle=(document.head?.querySelector('meta[property="og:title"]')?.content||'').trim();
      const only=videos.length===1 ? videos[0] : null;
      const main=only?.closest('main,[role=main]');
      const titles=main ? all('h1',main).filter(n=>inWork(n) && n.closest('main,[role=main]')===main &&
        !n.querySelector('input,textarea,select,script,style,iframe,[contenteditable]') &&
        n.textContent.trim().length>0 && n.textContent.trim().length<=2048) : [];
      const mainTitle=titles.length===1 ? titles[0] : null;
      const separatePlayer=only?.closest('video-js,.video-js,video[controls]') &&
        all('#videodetails h1,#videodetails h2,#videodetails h3,#videodetails h4,#videodetails .video-title')
          .some(n=>inWork(n) && n.textContent.trim());
      // A generic container may corroborate a lone tech, never break a tie.
      const selected=primary.length===1 ? primary[0] :
        (!primary.length && (ogTitle || mainTitle || separatePlayer || only?.closest('.video-container')) ? only : null);
      const player=selected && !videos.some(n=>n!==selected && shellFor(n)===shellFor(selected)) ? selected : null;
      let displayPlayer=player && shellFor(player);
      // Keep real breaks in their own player. A separate hidden/ended ad
      // or a recommendation must not mark the whole work as an ad break.
      const breaks=candidates.filter(n=>{
        if (n.ended || n.querySelector('video') || n.closest(hidden+','+outside+',#v_desc')) return false;
        if (n.closest(adState) && (n===player || visible(n))) return true;
        if (!n.closest(adLayer) || !visible(n)) return false;
        return !!(n.closest('.vjs-ad-container,#videodetails,#player_one,.video-container') || displayPlayer?.contains(n));
      });
      if (breaks.length) {
        const owned=displayPlayer && breaks.every(n=>displayPlayer.contains(n));
        return {preroll:true, breakPlayer:breaks.length===1 ? breaks[0] : null,
                running:breaks.some(n=>n.paused===false && !n.ended),
                displayPlayer:owned ? displayPlayer : null};
      }
      // Some Video.js builds mount the tech only after a real button tap.
      // Allow staging the control, never export a wrapper as a media source.
      if (!videos.length) {
        const shells=all('div.video-js');
        if (shells.length>100) return {};
        const controls=shells.filter(root=>{
          if (!root.closest(mainSelector+',.video-container') || !inWork(root) || root.closest(unrelated) ||
              root.querySelector('video,video-js,.video-js') || root.parentElement?.closest('video-js,.video-js')) return false;
          const button=\#(VerifiedSiteSession.playControl91);
          return button && inWork(button) && !button.closest(unrelated);
        });
        if (controls.length===1) displayPlayer=controls[0];
      }
      function workLengths() {
        const length=Number(document.head?.querySelector('meta[property="video:duration"],meta[property="og:video:duration"]')?.content);
        const result=Number.isFinite(length) && length>0 ? [length] : [];
        for (const node of all('#videodetails,#videodetails-content,#video-info,.video-info,[itemprop="duration"],.video-info-span')) {
          if (!inWork(node) || node.closest(unrelated)) continue;
          // On mobile the label may be a loose text node outside the player.
          const label=node.matches('.video-info-span') ? node.previousSibling?.textContent?.slice(-32) || '' : '';
          const match=/(?:时长|時長|片长|片長|duration|runtime)\s*[:：]?\s*(?:(\d{1,2}):)?(\d{1,2}):([0-5]\d)/i.exec(
            label+(node.childElementCount ? node.innerText : node.textContent).slice(0,2048));
          if (match) result.push(Number(match[1]||0)*3600+Number(match[2])*60+Number(match[3]));
        }
        return result;
      }
      return {player, displayPlayer, publicNode, inWork, workLengths, ogTitle, mainTitle, requireSource:!primary.length && !ogTitle && !!mainTitle,
              all, excluded, hidden};
    })()
    """#

  // The browser can match the selected DOM element before Video.js exposes
  // a source. This expression deliberately never returns a wrapper element.
  static let player91 = #"""
    (() => {
      const {player}=\#(work91Player);
      return player instanceof HTMLVideoElement ? player : null;
    })()
    """#

  // Only a single source declaration belonging to this work is eligible.
  // Parse a detached <source> without executing the page's script.
  private static let declaration91 = #"""
    () => {
      const root=player.closest('video-js,.video-js,#vid,#player') || player;
      const found=[];
      for (const tag of all('script:not([src])')) {
        if (tag.closest(hidden+','+excluded+',#v_desc') || !work.inWork(tag.parentElement)) continue;
        const owner=tag.closest('video,video-js,.video-js');
        if ((owner && owner!==player && owner!==root) ||
            (tag.type && !/^(?:text|application)\/javascript$/i.test(tag.type))) continue;
        if (!root.contains(tag) && !tag.closest('#videodetails') &&
            !(tag.parentElement===root.parentElement && (tag.previousElementSibling===root || tag.nextElementSibling===root))) continue;
        const text=tag.textContent;
        if (text.length>16500) continue;
        const m=/^\s*document\.write\(\s*strencode2\(\s*(["'])((?:%[0-9a-f]{2})+)\1\s*\)\s*\)\s*;?\s*$/i.exec(text);
        if (m && m[2].length<=16384) found.push(m[2]);
      }
      if (found.length!==1) return null;
      const fragment=found[0].replace(/%([0-9a-f]{2})/ig,(_,h)=>String.fromCharCode(parseInt(h,16)));
      if (!/^(?:\s*<source\s+[^<>]+>)+\s*$/i.test(fragment)) return null;
      const template=document.createElement('template');
      template.innerHTML=fragment;
      return Array.from(template.content.querySelectorAll('source[src]')).slice(0,8)
        .filter(el=>!el.matches(hidden+','+excluded))
        .map(el=>({src:el.getAttribute('src'),type:el.getAttribute('type')}));
    }
    """#

  private static let select91 = #"""
    ((playing, beforeLoad=false) => {
      const work=\#(work91Player);
      const {player,all,hidden,excluded}=work;
      if (!player) return work;
      const children=all(':scope > source',player);
      // Video.js can leave the original sources as direct children of
      // <video-js>, next to the one verified tech. Never search descendants.
      const shell=player.parentElement;
      if (!playing && shell?.matches('.video-js,video-js') && shell===work.displayPlayer)
        children.push(...all(':scope > source',shell));
      const sources=children.filter(n=>
        !n.closest(hidden+','+excluded) && !/(?:display\s*:\s*none|visibility\s*:\s*hidden)/i.test(n.getAttribute('style')||''));
      const pending={...work, preroll:true, running:player.paused===false && !player.ended};
      if (globalThis.__eroko91Ads?.has(player)) return pending;
      const marked=new Set();
      const mark=src=>{if (typeof src==='string' && src && src.length<=4096) {
        try { marked.add(new URL(src,location.href).href); } catch {}
      }};
      const declaredPlayer = !playing && globalThis.__eroko91Declared?.get?.(player) || [];
      for (const item of declaredPlayer) if (item.role==='excluded') mark(item.src);
      for (const n of children) {
        if (n.matches('[data-ad],.ad,.ads,.advert,.advertisement,.preroll') ||
            (!playing && (!sources.includes(n) || n.matches('[data-preview],.preview,.trailer')))) {
          mark(n.getAttribute('src')); mark(n.getAttribute('data-src'));
        }
      }
      const setup=player.closest('video[data-setup],video-js[data-setup],.video-js[data-setup]')?.getAttribute('data-setup');
      let configured=[];
      if (setup && setup.length<=32768) {
        let options;
        try { options=JSON.parse(setup); } catch {}
        if (Array.isArray(options?.sources)) configured=options.sources.slice(0,8);
        for (const item of configured) {
          if (item?.ad===true || item?.isAd===true || item?.preroll===true ||
              (!playing && (item?.hidden===true || item?.preview===true || item?.isPreview===true ||
                /^(?:ad|preroll|preview|teaser|trailer)$/i.test(item?.role)))) mark(item.src);
        }
      }
      let sawAd=false;
      // currentSrc is the browser's selected URL, not an HTML attribute. A blob
      // placeholder alone is not a playable address for the native player.
      const choice=({src,type}={})=>{
        if (typeof src!=='string' || !src || src.length>4096 || src.startsWith('?') || /[\x00-\x20\x7f<>"'#\\]/.test(src)) return null;
        const mime=typeof type==='string' ? type.split(';',1)[0].trim().toLowerCase() : '';
        const hls=/^(?:application\/(?:vnd\.apple\.mpegurl|x-mpegurl)|audio\/x-mpegurl)$/.test(mime);
        const mp4=mime==='video/mp4';
        try {
          const url=new URL(src,location.href);
          if (url.protocol!=='https:' || url.username || url.password || url.port ||
              url.href.length>4096 || url.hostname.length>253 ||
              !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(url.hostname) ||
              /\.(?:localhost|local|internal|lan|home|test|invalid)$/.test(url.hostname) ||
              [...url.searchParams.keys()].some(k=>/^(?:__cf_|cf_clearance|auth(?:orization)?|password|cookie|csrf|session(?:id)?|access_token|refresh_token)/i.test(k))) return null;
          const path=url.pathname;
          if (marked.has(url.href) || /^(?:ads?|adverts?|advertisements?|pre[-_]?roll)\./i.test(url.hostname) ||
              /(?:^|\/)(?:ads?|adverts?|advertisements?|pre[-_]?roll)(?:[.\/_-]|$)/i.test(decodeURIComponent(path))) {
            sawAd=true;
            return null;
          }
          if (/\.m3u8$/i.test(path)) return {selected:url.href, type:hls ? mime : ''};
          if (/\.(mp4|m4v)$/i.test(path)) return {selected:url.href, type:mp4 ? mime : ''};
          if (!(hls || mp4) || (!/\.php$/i.test(path) && /\.[a-z0-9]{1,8}$/i.test(path))) return null;
          return {selected:url.href, type:mime};
        } catch { return null; }
      };
      // A ten-second item can be legitimate. Require a separate full-length
      // duration on the work before distrusting an unmarked short asset.
      const initial=beforeLoad && declaredPlayer.find(s=>s.origin==='current' && s.role==='');
      const initialLength=Number(initial?.duration);
      const short=player.duration>0 && player.duration<=30;
      const seconds=short || declaredPlayer.length ? Math.max(0,...work.workLengths()) : 0;
      const earlyClip=beforeLoad && initialLength>0 && initialLength<=30 && seconds>initialLength*2;
      const mismatch=earlyClip || (short && seconds>player.duration*2);
      // The public player may already describe the clip before WebKit has
      // loaded its metadata. Keep its URL out of all fallback candidates.
      for (const item of declaredPlayer) {
        if (earlyClip && item===initial) continue;
        const length=Number(item.duration);
        if (length>0 && length<=30 && seconds>length*2) mark(item.src);
      }
      const current=player.currentSrc || player.getAttribute('src');
      const chosen=current && sources.find(n=>n.src===current && n.hasAttribute('type'));
      const active=choice({src:current, type:chosen ? chosen.getAttribute('type') : player.getAttribute('type')});
      const currentAd=sawAd;
      const runtime=globalThis.__eroko91Sources?.get?.(player);
      function* declared() {
        const declaration=\#(declaration91);
        yield* declaration() || [];
        for (const key of ['src','data-src']) {
          for (const n of sources) yield {src:n.getAttribute(key), type:n.getAttribute('type')};
        }
        yield* configured;
        yield {src:player.getAttribute('data-src'),type:player.getAttribute('type')};
      }
      // On a user-requested handoff use the actual, playing stream, never
      // another declaration left over from the start of the page.
      if (!playing) {
        // An ad URL is deliberately rejected by choice(). Its absence from
        // the allowlist must not disqualify a separate, declared movie.
        const loaded=declaredPlayer.find(item=>item.origin==='current') || runtime?.[0];
        const shortSource=earlyClip ? choice(initial) : mismatch && !active && !currentAd &&
          current?.startsWith('blob:') && loaded ? choice(loaded) : null;
        const options=[];
        // Only the current, unmarked lead-in and this same player's
        // independently declared movie can form a native sequence. Managed
        // ad breaks, previews and ambiguous quality lists stay in WebKit.
        function resolved() {
          // A blob is local to WebKit. Only the current source of the
          // verified tech may identify it, never another quality in a list.
          const clip=earlyClip ? shortSource :
            active || (loaded?.origin==='current' && loaded.role==='' && !Number(loaded.duration) ? shortSource : null);
          const opening=mismatch && clip && (earlyClip || player.currentSrc) && seconds>30 && options.length===1 &&
            !player.matches('.preview,.trailer,[data-preview]') &&
            !player.closest('[data-preview],.preview,.trailer') ? clip : null;
          return {...work,...options[0],options,opening,featureLength:seconds,initialLength:earlyClip ? initialLength : null};
        }
        function addOption(candidate) {
          const media=candidate && choice(candidate);
          if (!media || (mismatch && ((!earlyClip && media.selected===active?.selected) ||
              media.selected===shortSource?.selected))) return;
          if (!options.some(item=>item.selected===media.selected)) options.push(media);
        }
        // After activation the same-work response supersedes stale markup.
        // It may be offered for a duration-checked start or as the second
        // item after an independently identified opening, never as currentSrc.
        const response=declaredPlayer.find(item=>item.origin==='response');
        if (response && seconds>30 && (beforeLoad || mismatch)) {
          addOption(response);
          if (options.length) return resolved();
        }
        for (const candidate of declared()) {
          addOption(candidate);
          if (options.length===8) break;
        }
        if (options.length) return resolved();
        // A second quality of the current clip is not evidence of the
        // feature. Require a matching work length or an explicit main
        // source when replacing a preview. Never substitute an alternate
        // source for a stream that is currently playing during handoff.
        for (const item of declaredPlayer) {
          if (item.role==='excluded' || item.origin==='current' || item.origin==='response') continue;
          const duration=Number(item.duration);
          const matched=seconds>30 && duration>30 && Math.abs(seconds-duration)<=1;
          if (duration && seconds && !matched) continue;
          const standalone=item.origin==='media' && !active && !currentAd && !mismatch &&
            !short && !runtime?.length && (!current || current.startsWith('blob:'));
          if (!standalone && !matched && item.role!=='main') continue;
          addOption(item);
          if (options.length===8) break;
        }
        if (options.length) return resolved();
      }
      if (mismatch) return pending;
      if (active) return {...work, ...active};
      if (currentAd) return pending;
      if (Array.isArray(runtime)) for (const candidate of runtime.slice(0,8)) {
        if (beforeLoad && candidate.origin!=='current') continue;
        const media=candidate && choice(candidate);
        if (media) return {...work,...media};
      }
      if (sawAd) return pending;
      return work.requireSource ? {} : work;
    })
    """#

  private static let work91 = select91 + "(false)"
  static let current91 = select91 + "(true)"

  // Both paths require the current media of this exact work. A paused asset
  // may only be offered at zero if its real duration matches the work.
  static let playing91 = playback91(prepared: false)
  static let runningOpening91 = playback91(prepared: false, lead: true)
  static let prepared91 = playback91(prepared: true)
  private static func playback91(prepared: Bool, lead: Bool = false) -> String {
    VerifiedListing.common + #"""

    const select=\#(select91);
    const current=select(true);
    const {displayPlayer,inWork}=current;
    const player=current.player || (\#(lead ? "true" : "false") && current.breakPlayer);
    if (!(player instanceof HTMLVideoElement) ||
        document.fullscreenElement || document.webkitFullscreenElement || document.pictureInPictureElement ||
        player.webkitDisplayingFullscreen || player.webkitPresentationMode==='picture-in-picture' ||
        player.ended || !Number.isFinite(player.currentTime)) return null;
    const encode=({selected,type})=>{
      if (!selected || !link(selected)) return null;
      const source='<source src="'+escape(selected)+'"'+(type ? ' type="'+escape(type)+'"' : '')+'>';
      if (source.length>5461) return null;
      return 'document.write(strencode2("'+Array.from(source,c=>'%'+c.charCodeAt(0).toString(16).padStart(2,'0')).join('')+'"))';
    };
    let markup=encode(current), opening, duration=Number.isFinite(player.duration) ? player.duration : 0;
    if (\#(lead ? "true" : "false")) {
      // Only a moving pre-roll identified by the already staged transport.
      // The short item is never included in the work's line list.
      const stage=globalThis.__eroko91Stage;
      if (!current.preroll || !stage || stage.transport!==player || stage.url!==player.currentSrc ||
          !stage.root.isConnected || !stage.root.contains(player) || player.error || player.seeking ||
          player.paused || player.readyState<2 || !player.currentSrc || player.currentTime<0 ||
          !(duration>0 && duration<=30) || player.currentTime>=duration ||
          player.closest('a,form,aside,[hidden],.preview,.trailer,[data-preview],.related,.comments') ||
          (displayPlayer && displayPlayer!==stage.root)) return null;
      const raw=player.currentSrc;
      const blob=raw.startsWith('blob:');
      const declared=blob && globalThis.__eroko91Declared?.get(player)?.find(s=>s.origin==='current' && s.role==='');
      const src=blob ? declared?.src : raw;
      const u=typeof src==='string' && link(src);
      if (!u || u.href!==src || u.hash || u.hostname.length>253 ||
          !/^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$/.test(u.hostname) ||
          /\.(?:internal|lan|home|test|invalid)$/.test(u.hostname) ||
          /^(?:ads?|adverts?|advertisements?|pre[-_]?roll)\./i.test(u.hostname) ||
          /(?:^|\/)(?:ads?|adverts?|advertisements?|pre[-_]?roll)(?:[.\/_-]|$)/i.test(decodeURIComponent(u.pathname)) ||
          !/\.(mp4|m4v|m3u8)$/i.test(u.pathname)) return null;
      markup=encode({selected:u.href});
      if (!markup) return null;
      // A declared feature can be buffered in parallel. It is never used
      // until the actual player has switched to this exact stream.
      const pair=select(false);
      let upcoming;
      if (pair.opening?.selected===src && pair.player===player && pair.selected!==src &&
          pair.options?.length===1 && pair.featureLength>30) {
        const feature=encode(pair);
        if (feature) upcoming={markup:feature,duration:pair.featureLength};
      }
      stage.lead={video:player,url:raw};
      return JSON.stringify({markup,upcoming,offsetMS:Math.floor(player.currentTime*1000),running:true,duration});
    }
    if (\#(prepared ? "true" : "false")) {
      const stage=globalThis.__eroko91Stage;
      if (!stage || stage.root!==displayPlayer || globalThis.__eroko91Intent?.user ||
          player.currentTime!==0 || !player.paused || player.seeking || player.error ||
          player.played.length) return null;
      const durations=current.workLengths();
      if (!player.readyState && !player.currentSrc && !duration) {
        // With preload=none, Video.js may already declare the work while the
        // underlying tech has no currentSrc. Only offer that single choice
        // for native validation against an independent work duration.
        if (stage.tech!==player || current.preroll || !durations.length || durations[0]<=30 ||
            player.closest('[data-preview],.preview,.trailer') || !Number.isFinite(durations[0])) return null;
        const declared=select(false,true);
        if (declared.player!==player || declared.preroll || !declared.selected ||
            (declared.options && declared.options.length!==1)) return null;
        markup=encode(declared);
        duration=durations[0];
        if (declared.opening) {
          const intro=encode(declared.opening);
          if (!intro || !declared.initialLength || intro===markup) return null;
          opening={markup:intro,duration:declared.initialLength};
        }
      } else if (!player.currentSrc || player.readyState<1 || duration<=0) return null;
      else if (duration<=30) {
        const pair=select(false);
        if (!pair.opening || pair.player!==player ||
            (pair.opening.selected!==player.currentSrc && !player.currentSrc.startsWith('blob:')) ||
            pair.selected===pair.opening.selected || !durations.length || durations[0]<=30) return null;
        const intro=encode(pair.opening);
        if (!intro) return null;
        opening={markup:intro,duration};
        markup=encode(pair);
        duration=durations[0];
      }
      if (!durations.length || !durations.every(d=>Math.abs(d-duration)<=2)) return null;
      // Re-read late responses after a failed native probe, but never
      // load the same stale declaration again during an idle recheck.
      if (stage.recheck) {
        delete stage.recheck;
        if (stage.lastPrepared===markup) return null;
      }
      if (markup) stage.lastPrepared=markup;
    } else if (!player.currentSrc || player.readyState<2 || player.currentTime<=0) return null;
    if (!markup) return null;
    const atStart=globalThis.__eroko91Stage?.root===displayPlayer && !globalThis.__eroko91Intent?.user &&
      duration>30 && player.currentTime<1.5 && !player.seeking;
    return JSON.stringify({markup,opening,atStart,offsetMS:Math.floor(player.currentTime*1000),
      running:!player.paused && !player.seeking,duration});
    """#
  }

  static let ready91 = #"""
    (() => {
      const {gate,selected}=\#(work91);
      return !!gate || !!selected;
    })()
    """#

  // Normalize only a detached, inert copy of this document. Preserve access
  // notices and surrounding markup for the source's own checks. Never mutate
  // the live video or cause a second request to the media server.
  static let document91 = #"""
    (() => {
      const {gate,player,selected,type,options,preroll,running}=\#(work91);
      if (gate) return html;
      if (preroll) {
        if (waitForPlayer) return running ? 'PREROLL' : 'SETTLING';
        const copy=document.implementation.createHTMLDocument('').importNode(document.documentElement,true);
        copy.setAttribute('data-eroko-91-preroll','1');
        return copy.outerHTML;
      }
      if (!selected) return waitForPlayer ? 'SETTLING' : html;
      const players=Array.from(document.querySelectorAll('video,video-js'));
      const index=players.indexOf(player);
      const copy=document.implementation.createHTMLDocument('').importNode(document.documentElement,true);
      const copies=copy.querySelectorAll('video,video-js');
      const video=copies[index];
      if (!video) return html;
      // The plugin parses without CSS or the live media element. Preserve
      // the same single player and the same ordered choices in its inert copy.
      for (const other of copies) if (other!==video && !other.contains(video)) other.setAttribute('hidden','');
      for (const child of video.querySelectorAll(':scope > source')) child.remove();
      video.closest('video[data-setup],video-js[data-setup],.video-js[data-setup]')?.removeAttribute('data-setup');
      video.removeAttribute('data-src');
      video.removeAttribute('type');
      video.setAttribute('src',selected);
      if (type) video.setAttribute('type',type);
      for (const option of options || [{selected,type}]) {
        const child=copy.ownerDocument.createElement('source');
        child.setAttribute('src',option.selected);
        if (option.type) child.setAttribute('type',option.type);
        video.appendChild(child);
      }
      for (const script of copy.querySelectorAll('script:not([src])')) {
        if (/^\s*document\.write\(\s*strencode2\(/i.test(script.textContent)) script.remove();
      }
      return copy.outerHTML;
    })()
    """#

  // Use the same fields as the public source parser. Only return playback
  // candidates separately to a matching, short-lived playback request.
  private static let metadata = #"""
    const publicLinks = (selector, pattern) => nodes(selector,document,64).map(a => {
      const url=local(a), label=text(a,256);
      return url && pattern.test(url.pathname) && label ? anchor(url.origin+url.pathname,label) : '';
    }).join('');
    function* playerData() {
      let remaining=1024*1024;
      for (const el of nodes('script:not([src])',document,64)) {
        if (!safe(el)) continue;
        const s=el.textContent || '';
        if (s.length>262144 || (remaining-=s.length)<0) continue;
        yield s;
      }
    }
    const playerPoster=coverURL(null,attr(query('video[poster]'),'poster'))?.href || poster(null);
    let html='', playback='';
    if (site==='hanime1') {
      const title=text(query('#shareBtn-title')) || meta('title').replace(/\s*-\s*Hanime1\.me\s*$/i,'');
      if (!title || title.length>2048 || !query('#shareBtn-title,video')) return null;
      html=tag('h1 id="shareBtn-title"',title)+image(playerPoster)+
        tag('span id="video-artist-name"',text(query('#video-artist-name'),256))+
        tag('div class="video-caption-text"',text(query('.video-caption-text'),8192));
      for (const a of nodes('.single-video-tag a[href]',document,64)) {
        const u=local(a), label=text(a,256), keyword=u?.searchParams.get('tags[]');
        if (u?.pathname==='/search' && label && keyword && keyword.length<=256)
          html+='<div class="single-video-tag">'+anchor('/search?tags%5B%5D='+encodeURIComponent(keyword),label)+'</div>';
      }
      for (const el of nodes('video source[src],[data-url*=".mp4"],a[href*=".mp4"]',document,24)) {
        const src=media(attr(el,'src') || attr(el,'data-url') || attr(el,'href'),/\.mp4$/i);
        const q=Number(attr(el,'size') || /-(\d{3,4})p\.mp4/i.exec(src)?.[1]);
        if (src && Number.isInteger(q) && q>=144 && q<=4320)
          playback+='<source size="'+q+'" src="'+escape(src)+'">';
      }
      if (playback) playback='<video>'+playback+'</video>';
    } else if (site==='jable') {
      const title=text(query('.video-info h4'));
      if (!title) return null;
      html=image(playerPoster)+'<div class="video-info">'+tag('h4',title)+
        tag('div class="desc"',text(query('.video-info .desc'),8192))+
        '<div class="tags">'+publicLinks('.video-info .tags a,.video-info .models a',/^\/(?:tags|models)\/[\w%+-]+\/$/)+'</div></div>';
      for (const data of playerData()) {
        const url=media(/\bhlsUrl\s*=\s*['"](https:\/\/[^'"\s]+)['"]/.exec(data)?.[1],/\.m3u8$/i);
        if (url) { playback="hlsUrl = '"+url+"'"; break; }
      }
    } else if (site==='missav') {
      const title=text(query('h1')) || meta('title');
      if (!title || title.length>2048 || !query('h1,video')) return null;
      html=tag('h1',title)+image(playerPoster)+'<meta property="og:description" content="'+escape(meta('description').slice(0,8192))+'">'+
        '<div class="space-y-2">'+publicLinks('.space-y-2 a',/^\/(?:dm\d*\/)?cn\/(?:genres|actresses|makers|series|directors|labels)\/[\w%+.-]+$/)+'</div>';
      const date=attr(query('time[datetime]'),'datetime').slice(0,10);
      if (/^\d{4}-\d\d-\d\d$/.test(date)) html+='<time datetime="'+date+'"></time>';
      const duration=meta('video:duration');
      if (/^\d{1,7}$/.test(duration)) html+='<meta property="og:video:duration" content="'+duration+'">';
      // Never export packed script content. The existing parser accepts a
      // literal with an empty dictionary for public video sources.
      for (const el of nodes('video[src],video source[src]',document,16)) {
        const src=media(attr(el,'src'),/\/(?:playlist|[0-9]{3,4}p\/[^/]+)\.m3u8$/);
        if (src && !/[;|]/.test(src)) playback+="}('"+src+"',2,0,''.split('|')\n";
      }
    } else if (site==='hentaihaven') {
      const title=text(query('h1,.entry-title'));
      if (!title) return null;
      let chapters='';
      for (const a of nodes('a[href*="/episode-"]',document,500)) {
        const u=local(a);
        if (u && u.pathname.startsWith(location.pathname) && /^episode-\d{1,8}\/?$/.test(u.pathname.slice(location.pathname.length)))
          chapters+=anchor(u.pathname,'');
      }
      if (!chapters) return null;
      html=tag('h1',title)+image(playerPoster)+chapters;
      playback=chapters;
    } else if (site==='spankbang') {
      const title=text(query('#new-video-page h1,h1'));
      if (!title || !query('#new-video-page,#player_cover_img')) return null;
      html=tag('h1',title)+image(poster(query('#player_cover_img')));
      for (const data of playerData()) {
        const begin=data.indexOf('var stream_data'), end=data.indexOf('};',begin);
        if (begin<0 || end<=begin) continue;
        const streams={};
        for (const field of data.slice(begin,end).matchAll(/['"](\d{3,4}p|4k)['"]\s*:\s*\[([^\]]*)\]/g)) {
          const src=media(/['"]([^'"]+)['"]/.exec(field[2])?.[1]?.replaceAll('\\/','/'),/\.mp4$/i);
          if (src && Object.keys(streams).length<16) streams[field[1]]=[src];
        }
        if (Object.keys(streams).length) { playback='var stream_data = '+JSON.stringify(streams)+';'; break; }
      }
    } else if (site==='porn91') {
      const {player,selected,type,publicNode,inWork,ogTitle,mainTitle}=\#(work91);
      if (!publicNode) return null;
      const heading=selector=>text(nodes(selector).find(inWork));
      const title=heading('#videodetails h4,#videodetails h1') ||
        heading('#videodetails h2,#videodetails h3,#videodetails .video-title') ||
        ((player || publicNode(query('#videodetails'))) && ogTitle) ||
        (player && (text(mainTitle) || heading('main h1,[role=main] h1,h1.video-title,#video-title') || document.title.trim()));
      if (!title || title.length>2048) return null;
      const cover=coverURL(null,attr(player,'poster'))?.href || poster(null);
      html='<div id="videodetails">'+tag('h4',title)+'</div>'+(cover ? image(cover) : '')+
        tag('div id="v_desc"',text(nodes('#v_desc').find(publicNode),8192));
      const src=selected && link(selected)?.href;
      if (src) {
        // The source reads a percent-encoded source element. Encode just
        // that element, never the site's script or its other arguments.
        const value='<source src="'+escape(src)+'"'+(type ? ' type="'+escape(type)+'"' : '')+'>';
        if (value.length<=5461) playback='document.write(strencode2("'+Array.from(value,c=>'%'+c.charCodeAt(0).toString(16).padStart(2,'0')).join('')+'"))';
      }
    } else if (site==='literotica_audio') {
      const title=text(query('h1'));
      const src=media(attr(query('audio[src],audio source[src]'),'src'),/\.(mp3|m4a|mp4|m3u8)$/i);
      if (!title || !src) return null;
      playback=tag('h1',title)+'<audio src="'+escape(src)+'"></audio>';
      const description=attr(query('meta[name=description]',document.head),'content');
      html=playback+tag('a rel="author"',text(query('a[rel=author],a[href*="/authors/"]'),256))+
        '<meta name="description" content="'+escape(description.slice(0,4096))+'">';
    } else if (site==='koreanbj_recording') {
      const title=text(query('h1'));
      if (!title || !playerPoster || !/korean\s*bj/i.test(document.title)) return null;
      html='<title>Korean BJ</title>'+tag('h1',title)+image(playerPoster);
      const src=media(attr(query('video#player source[src]'),'src'),/^\/videos\/\d+\.mp4$/i);
      if (src) playback='<title>Korean BJ</title><video id="player"><source src="'+escape(src)+'"></video>';
    }
    if (choicesOnly) return playback || null;
    if (!html) return null;
    html+=list(true) || '';
    return JSON.stringify({html,playback: playback || null});
    """#
}
