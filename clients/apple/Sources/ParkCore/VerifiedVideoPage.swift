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
      const title=text(query('#videodetails h4,#videodetails h1')) || (query('video') && meta('title'));
      if (!title || title.length>2048) return null;
      html='<div id="videodetails">'+tag('h4',title)+'</div>'+image(playerPoster)+tag('div id="v_desc"',text(query('#v_desc'),8192));
      const src=media(attr(query('video source[src]'),'src'),/\.mp4$/i);
      if (src) {
        // The source reads a percent-encoded source element. Encode just
        // that element, never the site's script or its other arguments.
        const value='<source src="'+escape(src)+'">';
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
