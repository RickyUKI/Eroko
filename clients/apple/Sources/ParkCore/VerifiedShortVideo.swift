import Foundation

/// Fixed public GET routes only. The recommendation service, sign-in pages
/// and player origins never receive a document handoff.
enum VerifiedShortVideo {
  static func isList(source: String, address: String) -> Bool {
    guard address.utf8.count <= 8192, let url = URLComponents(string: address),
          url.string == address, url.fragment == nil else { return false }
    let path = url.percentEncodedPath
    let query = url.percentEncodedQuery
    let page = #"(?:[2-9]|[1-9][0-9]{1,7})"#
    let keyword = #"(?:[A-Za-z0-9_!~*'().+-]|%[a-fA-F0-9]{2})+"#
    func matches(_ pattern: String, _ input: String) -> Bool {
      input.range(of: #"\A"# + pattern + #"\z"#, options: .regularExpression) != nil
    }
    switch source {
    case "ixxx":
      return matches(#"https://www\.ixxx\.com/rating(?:\?page="# + page + ")?", address)
    case "tikporn":
      // The cursor endpoint reuses a work URL but exposes related cards only.
      if work(source: source, address: address) != nil { return true }
      guard address.hasPrefix("https://tik.porn/"), path == "/" else { return false }
      guard let query else { return true }
      return matches("s=" + keyword + "(?:&page=" + page + ")?", query)
    case "av123":
      guard address.hasPrefix("https://123av.com/cn/") else { return false }
      if path == "/cn/search", let query {
        return matches("keyword=" + keyword + "&sort=(?:relevant|release_date|recent|hot|today|week|month)(?:&page=" + page + ")?", query)
      }
      guard query == nil || matches("page=" + page, query ?? "") else { return false }
      if ["/cn/hot", "/cn/recent", "/cn/new"].contains(path) { return true }
      guard matches(#"/cn/(?:genres|actresses|makers|series|tags)/(?:[a-zA-Z0-9_+-]|%[a-fA-F0-9]{2}){1,512}"#, path),
            let label = path.split(separator: "/").last?.removingPercentEncoding
      else { return false }
      return label.rangeOfCharacter(from: .controlCharacters) == nil &&
        label.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\%?#.")) == nil
    default:
      return false
    }
  }

  static func work(source: String, address: String) -> String? {
    let prefix: String, pattern: String
    switch source {
    case "tikporn":
      prefix = "https://tik.porn/video/"
      pattern = #"\A[1-9][0-9]{0,11}\z"#
    case "av123":
      prefix = "https://123av.com/cn/v/"
      pattern = #"\A[a-z0-9][a-z0-9_-]{1,120}\z"#
    default:
      return nil
    }
    guard address.hasPrefix(prefix), address.utf8.count <= 160 else { return nil }
    let id = String(address.dropFirst(prefix.count))
    return id.range(of: pattern, options: .regularExpression) != nil ? id : nil
  }

  static func script(source: String, detail: Bool) -> String {
    switch source {
    case "ixxx" where !detail: return ranking
    case "tikporn": return tikData + "\n" + (detail ? tikDetail : tikList)
    case "av123": return avData + "\n" + (detail ? avDetail : avList)
    default: return "return null;"
    }
  }

  // iXXX is an index. The destination is a public URL, never a grant to the
  // destination site. Rebuild only the /out/?l= value consumed by target().
  private static let ranking = #"""
    if (choicesOnly || document.querySelector('#splash-page[open], #splash-page:not(dialog), #age-verification[open], #age-verification:not(dialog)')) return null;
    const destinations = new Set([
      'eporner.com','xh.partners','xh.video','xhamster.com','xhsocial.com','abxxx.tube','abxxx.com',
      'vid-xm.com','xmilf.com','videotxxx.com','txxx.me','videopornl.com','pornl.com','vid-pt.com',
      'porntop.com','xozilla.xxx','pornid.xxx','avideos.xxx','theyarehuge.com','inxxx.com',
      'dafreeporn.com','xhand.net','amateur8.com','maturetubehere.com','sortporn.com','lesbian8.com',
      'pornone.com','ok.xxx'
    ]);
    function outbound(raw) {
      const origin = link(raw);
      if (origin?.origin !== location.origin || origin.pathname !== '/out/' || raw.includes('#') ||
          origin.searchParams.size !== 1) return null;
      const encoded = origin.searchParams.get('l');
      if (!encoded || !/^[a-zA-Z0-9+/]+={0,2}$/.test(encoded)) return null;
      let value;
      try { value = atob(encoded); } catch { return null; }
      if (!/^https:\/\/[a-z0-9.-]+\/(?:videos?[-/]|watch\/)[a-zA-Z0-9_.~/-]+$/.test(value)) return null;
      const target = link(value);
      if (!target || target.href !== value || !destinations.has(target.hostname.replace(/^www\./, ''))) return null;
      return '/out/?l=' + encodeURIComponent(btoa(target.href));
    }
    let html = '';
    for (const a of Array.from(document.querySelectorAll('a.item-link[href]')).slice(0, 100)) {
      if (a.closest('form, [hidden], [contenteditable]')) continue;
      const href = outbound(a.getAttribute('href'));
      if (!href) continue;
      const image = a.querySelector('img');
      const title = (a.getAttribute('title') || image?.getAttribute('alt') || '').trim();
      if (!title || title.length > 1024) continue;
      const cover = coverURL(image);
      const art = cover && /(^|\.)ixxx\.com$/.test(cover.hostname) &&
        /\.(?:jpg|jpeg|webp|png|avif)$/i.test(cover.pathname) && !cover.search ?
        '<img src="' + escape(cover.href) + '">' : '';
      const badges = Array.from((a.closest('.card') || a).querySelectorAll('.badge')).slice(0, 10);
      const preview = badges.some(b => /^(preview|trailer|sample|预览|預覽)$/i.test(b.innerText.trim()));
      const duration = a.querySelector('.badge')?.innerText?.trim();
      html += '<div class="card"><a class="item-link" href="' + href + '" title="' + escape(title) + '">' +
        art + (/^[\d:]{1,12}$/.test(duration) ? '<span class="badge">' + duration + '</span>' : '') +
        '</a>' + (preview ? '<span class="badge">Preview</span>' : '') + '</div>';
    }
    if (!html) return null;
    const page = Number(new URL(expected).searchParams.get('page') || '1') + 1;
    const next = '/rating?page=' + page;
    if (page < 100000000 && Array.from(document.querySelectorAll('a[href*="page="]')).slice(0, 100).some(a =>
        !a.closest('form, [hidden], [contenteditable]') && a.innerText.trim() === String(page) &&
        [next, '?page=' + page, location.origin + next].includes(a.getAttribute('href')))) {
      html += '<a href="' + next + '">' + page + '</a>';
    }
    return html;
    """#

  // The site parser only reads #__NEXT_DATA__.textContent. Use an inert div,
  // serializing new records instead of copying the page's JSON or any scripts.
  private static let tikData = #"""
    const scriptNode = document.querySelector('script#__NEXT_DATA__[type="application/json"]');
    if (!scriptNode || scriptNode.closest('form, [contenteditable]') || scriptNode.hasAttribute('src') ||
        scriptNode.textContent.length > 4194304) return null;
    let props;
    try { props = JSON.parse(scriptNode.textContent)?.props?.pageProps; } catch { return null; }
    if (!props) return null;
    function wrap(pageProps) {
      const text = JSON.stringify({props: {pageProps}}).replaceAll('&', '\\u0026')
        .replaceAll('<', '\\u003c').replaceAll('>', '\\u003e');
      return '<div id="__NEXT_DATA__">' + text + '</div>';
    }
    function resource(raw, media) {
      if (typeof raw !== 'string') return null;
      const url = link(raw);
      if (!url || !/(^|\.)tik\.porn$/i.test(url.hostname) ||
          (media ? !/\.(mp4|m3u8)$/i.test(url.pathname) : !/\.(jpe?g|png|webp|gif|avif)$/i.test(url.pathname))) return null;
      for (const key of url.searchParams.keys()) {
        if (/cookie|session|password|auth|csrf|__cf_|cf_clearance/i.test(key)) return null;
      }
      return url.href;
    }
    function validID(raw) {
      return (typeof raw === 'string' || Number.isSafeInteger(raw)) && /^[1-9]\d{0,11}$/.test(String(raw));
    }
    function card(v) {
      const id = v?.id ?? v?.video_id;
      const title = v?.metadata?.title || v?.action_name || v?.texts?.title;
      if (!validID(id) || typeof title !== 'string' || !title.trim() || title.length > 1024) return null;
      const item = {id: String(id), metadata: {title: title.trim()}};
      const poster = resource(v.poster || v.poster_url, false);
      if (poster) item.poster = poster;
      for (const [key,value] of [['duration',v.duration], ['likes',v.likes ?? v.like_count], ['views',v.views ?? v.view_count]]) {
        if (typeof value === 'number' && Number.isFinite(value) && value >= 0) item[key] = value;
        else if (typeof value === 'string' && /^[\d:.]{1,18}$/.test(value)) item[key] = value;
      }
      return item;
    }
    """#

  private static let tikList = #"""
    function rows(data) { return Array.isArray(data) ? data.slice(0, 100).map(card).filter(Boolean) : []; }
    if (location.search) {
      const p = props.initialVideoResults?.pagination, params = new URL(expected).searchParams;
      const page = Number(params.get('page') || '1');
      const data = rows(props.initialVideoResults?.data);
      if (!data.length || Number(p?.page) !== page) return null;
      const pagination = {page, hasMore: p.hasMore === true};
      if (Number.isSafeInteger(p.totalPages) && p.totalPages >= page) pagination.totalPages = p.totalPages;
      return wrap({initialVideoResults: {data, pagination}});
    }
    const related = rows(props.initialRelatedVideos?.data);
    if (location.pathname !== '/') {
      if (!related.length || !validID(props.firstVideo?.id) ||
          String(props.firstVideo.id) !== location.pathname.slice(7)) return null;
      return wrap({initialRelatedVideos: {data: related}});
    }
    const data = rows(props.videos?.data);
    if (!Array.isArray(props.videos?.data) || !(data.length || related.length)) return null;
    return wrap({videos: {data}, initialRelatedVideos: {data: related}});
    """#

  private static let tikDetail = #"""
    const first = props.firstVideo;
    if (!validID(first?.id) || String(first.id) !== location.pathname.slice(7)) return null;
    const sources = [first.source, ...(Array.isArray(first.sources) ? first.sources.slice(0, 32) : [])]
      .map(s => resource(s?.src, true)).filter(Boolean).map(src => ({src}));
    const playback = sources.length ? wrap({firstVideo: {id: String(first.id), sources}}) : null;
    if (choicesOnly) return playback;
    const item = card(first);
    if (!item) return null;
    item.tags = [first.action, ...(Array.isArray(first.tags) ? first.tags.slice(0, 64) : [])]
      .filter(t => typeof t?.name === 'string' && t.name.length <= 240).map(t => ({name: t.name}));
    return JSON.stringify({html: wrap({firstVideo: item}), playback});
    """#

  private static let avData = #"""
    function label(node) {
      if (!node || node.closest('form, [hidden], [contenteditable]') ||
          node.querySelector('script, style, input, textarea, select, iframe, [contenteditable]')) return '';
      const text = node.innerText.trim();
      return text.length <= 2048 ? escape(text) : '';
    }
    function poster(url) {
      if (!url || !/(^|\.)123av\.(?:me|com)$/i.test(url.hostname) ||
          !/\.(?:jpe?g|png|webp|gif|avif)$/i.test(url.pathname)) return '';
      return url.origin + url.pathname;
    }
    """#

  private static let avList = #"""
    let html = '';
    for (const card of Array.from(document.querySelectorAll('.card')).slice(0, 100)) {
      const a = card.querySelector('.card__title a[href]'), title = label(a);
      const target = link(a?.getAttribute('href'));
      if (!title || target?.origin !== location.origin || !/^\/cn\/v\/[a-z0-9][a-z0-9_-]{1,120}$/.test(target.pathname)) continue;
      const img = card.querySelector('img.card__img');
      const cover = img && !img.closest('form, [contenteditable]') && poster(coverURL(img));
      const duration = label(card.querySelector('.card__dur'));
      html += '<div class="card"><div class="card__title"><a href="' + target.pathname + '">' + title + '</a></div>' +
        (cover ? '<img class="card__img" src="' + escape(cover) + '">' : '') +
        (/^[\d:]{1,12}$/.test(duration) ? '<span class="card__dur">' + duration + '</span>' : '') + '</div>';
    }
    if (!html) return null;
    let pages = 0;
    for (const a of Array.from(document.querySelectorAll('a[href*="page="]')).slice(0, 100)) {
      if (a.closest('form, [contenteditable]')) continue;
      const raw = a.getAttribute('href');
      const url = link(raw.startsWith('?') ? location.pathname + raw : raw);
      if (url?.origin !== location.origin || url.pathname !== location.pathname) continue;
      const n = url.searchParams.get('page');
      if (/^[1-9]\d{0,7}$/.test(n)) pages = Math.max(pages, Number(n));
    }
    return html + (pages ? '<a href="?page=' + pages + '"></a>' : '');
    """#

  private static let avDetail = #"""
    const node = document.querySelector('.watch__main[x-data]');
    if (!node || node.closest('form, [contenteditable]')) return null;
    // Decode a literal only. Never evaluate Alpine expressions or preserve
    // any site-provided player settings, recommendations or request keys.
    const raw = node.getAttribute('x-data');
    if (raw.length > 131072) return null;
    const match = /^player\(JSON\.parse\('((?:\\.|[^'\\])*)'\)/.exec(raw);
    if (!match) return null;
    const literal = match[1].replace(/\\(u[0-9a-f]{4}|x[0-9a-f]{2}|[\\/'"nrt])/gi, (_, e) =>
      e[0] === 'u' || e[0] === 'x' ? String.fromCharCode(parseInt(e.slice(1), 16)) :
      ({n:'\n', r:'\r', t:'\t'})[e] || e);
    let rows;
    try { rows = JSON.parse(literal); } catch { return null; }
    if (!Array.isArray(rows) || rows.length > 100) return null;
    const episode = rows.find(row => typeof row?.url === 'string' && row.url.length <= 4096 &&
      /^https:\/\/sadie-shop\.site\/e\/[a-z0-9_]{1,256}(?:\?[^\s#]*)?$/i.test(row.url));
    if (!episode) return null;
    const url = link(episode.url);
    if (!url) return null;
    const base = url.origin + url.pathname;
    function player(address) {
      const json = escape(JSON.stringify([{url: address}]));
      return '<div class="watch__main" x-data="player(JSON.parse(\'' + json + '\'))"></div>';
    }
    const playback = player(base);
    if (choicesOnly) return playback;
    const title = label(document.querySelector('h1'));
    if (!title) return null;
    const cover = poster(coverURL(null, url.searchParams.get('poster')));
    const html = '<h1>' + title + '</h1>' + player(base + (cover ? '?poster=' + encodeURIComponent(cover).replaceAll("'", "%27") : ''));
    return JSON.stringify({html, playback});
    """#
}
