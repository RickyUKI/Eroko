/* 静态解码已验证的媒体元素百分号字符串，不执行远程脚本。 */
Park.register({
  i18n: {
    "zh-Hant": {"91视频":"91視頻","成人视频社区，支持推荐、搜索和原画播放": "成人影片社群，支援推薦、搜尋和原畫播放", "请求过于频繁，请稍后重试": "請求過於頻繁，請稍後重試"},
    "ja": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "おすすめ・検索・元画質再生に対応した成人向け動画コミュニティ", "请求过于频繁，请稍后重试": "リクエストが多すぎます。しばらくしてから再試行してください"},
    "ko": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "추천, 검색 및 원본 화질 재생을 지원하는 성인 동영상 커뮤니티", "请求过于频繁，请稍后重试": "요청이 너무 많습니다. 잠시 후 다시 시도하세요"},
    "en": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "Adult video community with recommendations, search and original-quality playback", "请求过于频繁，请稍后重试": "Too many requests. Try again later."},
    "es": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "Comunidad de vídeos para adultos con recomendaciones, búsqueda y calidad original", "请求过于频繁，请稍后重试": "Demasiadas solicitudes. Inténtalo más tarde."},
    "ru": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "Сообщество видео для взрослых с рекомендациями, поиском и оригинальным качеством", "请求过于频繁，请稍后重试": "Слишком много запросов. Повторите попытку позже."},
    "ar": {"91视频":"91porn","成人视频社区，支持推荐、搜索和原画播放": "مجتمع فيديوهات للبالغين مع توصيات وبحث وتشغيل بالجودة الأصلية", "请求过于频繁，请稍后重试": "طلبات كثيرة جدًا. حاول مرة أخرى لاحقًا."},
  },
  key: 'porn91', name: '91视频', version: '0.0.31', minAppVersion: '0.13.6', type: 'video', category: 'adult', color: '#D81B60',
  description: '成人视频社区，支持推荐、搜索和原画播放', homepage: 'https://91porn.com', domains: ['91porn.com'], language: 'zh',
  network: {mode: 'auto', vpnHint: true}, imageHeaders: {Referer: 'https://91porn.com/'},
  media: {mode: 'native', scope: 'session', origin: 'https://91porn.com'},
  account: {
    type: 'cookies', title: '登录', hint: '在打开的页面中正常登录', fields: [],
    loginUrl: 'https://91porn.com/', cookieUrl: 'https://91porn.com/',
    async login() {
      this.recentWorks = Park.utils.lruMap(8);
      const state = await this.account.status.call(this);
      if (!state.loggedIn) throw Park.error('LOGIN_REQUIRED', '需要登录');
      return {name: state.name};
    },
    async logout() {
      this.recentWorks = Park.utils.lruMap(8);
      await this.cookies.clear(this.account.cookieUrl);
    },
    async status() {
      const guest = {loggedIn: false, name: ''};
      if (!Object.keys(await this.cookies.get(this.account.cookieUrl)).length) return guest;
      // 移动版的账号栏在导航上方，首页还会显示登录记录。只有首页缺少明确标记时才复查分类页。
      for (const address of [this.account.cookieUrl, this.BASE + '/v.php?category=rf&viewtype=basic']) {
        // 与登录窗口、详情使用同一浏览器会话，避免首页在另一客户端收到独立验证。
        const {doc, url} = await this.readPage(address, 'browser');
        const path = new URL(url).pathname;
        if (/^\/login(?:\.php)?\/?$/i.test(path)) return guest;
        if (!['/', '/index.php', '/v.php'].includes(path)) throw Park.error('PARSE', '账号状态无效');
        const loggedIn = this.accountMarker(doc, url, path !== '/v.php');
        if (loggedIn !== null) return {loggedIn, name: loggedIn ? this.accountDisplayName(doc, url) : ''};
      }
      throw Park.error('PARSE', '账号状态无效');
    },
  },
  accountDisplayName(doc, url) {
    // 只读取账号栏或独立欢迎标题，不从正文、IP 记录或视频作者猜测名称。
    const names = new Set();
    const excluded = 'article, [role=article], .comments, .comment-body, .video-item, #v_desc, .thumbnail, footer, aside, form, .modal';
    for (const link of doc.querySelectorAll('a[href]')) {
      if (link.closest(excluded) || !/logout/i.test(link.getAttribute('href'))) continue;
      const exit = Park.url.site(this, link.getAttribute('href'), url);
      if (!exit || !this.siteUrl(exit) || !/^\/logout(?:\.php)?\/?$/i.test(exit.pathname)) continue;
      const bar = link.parentElement;
      if (!bar || bar.tagName === 'BODY') continue;
      const found = /^([\p{L}\p{N}_-]{1,48})\s*(?:[✉📧📩]\uFE0F?)?\s*[（(]\s*\d+\s*[）)]\s*(?:退\s*出(?:登[录錄])?|登出|注销|註銷|log\s*out|sign\s*out)$/iu.exec(Park.html.text(bar));
      if (found) names.add(found[1]);
    }
    if (new URL(url).pathname !== '/v.php') {
      for (const node of doc.querySelectorAll('h1,h2,h3,h4,h5,h6,.panel-heading,.panel-title,div')) {
        if (node.matches('div:not(.panel-heading):not(.panel-title)') &&
            !/用[户戶][状狀][态態]/.test(node.nextElementSibling?.textContent?.trim().slice(0,24) || '')) continue;
        if (node.closest(excluded)) continue;
        const heading = /^(?:欢迎|歡迎|welcome)\s*[,，]\s*([\p{L}\p{N}_-]{1,48})$/iu.exec(Park.html.text(node));
        if (heading) names.add(heading[1]);
      }
    }
    return names.size === 1 ? [...names][0] : '';
  },
  accountMarker(doc, url, home) {
    if (doc.querySelector('script[src*="challenge-platform/h/"][src*="/orchestrate"]') ||
        /^(?:Just a moment(?:\.{3}|…)?|Attention Required!?\s*\|\s*Cloudflare)$/i.test(Park.html.text(doc.querySelector('title'))))
      throw Park.error('CONFIRM_REQUIRED', '站点需要在浏览器中确认后访问', {url});
    // 账号首页不一定有影片链接。只核对当前页面，排除模板、脚本提示和收起的登录弹窗。
    for (const hidden of doc.querySelectorAll('script, style, template, noscript, [hidden], [aria-hidden="true"], .hidden, .d-none')) hidden.remove();
    for (const node of doc.querySelectorAll('[style]')) {
      if (/(?:^|;)\s*(?:display\s*:\s*none|visibility\s*:\s*hidden)\s*(?:!important\s*)?(?:;|$)/i.test(node.getAttribute('style'))) node.remove();
    }
    const visible = Park.html.text(doc.querySelector('body') || doc.documentElement);
    if (doc.querySelector('#challenge-form, #challenge-stage, #cf-challenge-running, [id^="cf-chl-"], .g-recaptcha, .cf-turnstile, iframe[src^="https://challenges.cloudflare.com/"]') ||
        /at least 18 years|请确认您已满|請確認您已滿/i.test(visible))
      throw Park.error('CONFIRM_REQUIRED', '站点需要在浏览器中确认后访问', {url});
    if (doc.querySelector('#cf-error-details, #cf-error-title')) throw Park.error('BLOCKED', '站点需要在浏览器中确认后访问');
    if (doc.querySelector('input[type="password"], input[autocomplete="one-time-code"]')) return false;
    let menuExit = false, mobileExit = false, exit = false;
    for (const entry of doc.querySelectorAll('a[href], form[action]')) {
      const raw = entry.getAttribute('href') || entry.getAttribute('action');
      if (!/log(?:in|out)/i.test(raw)) continue;
      const target = Park.url.site(this, raw.trim(), url);
      if (!target || !this.siteUrl(target)) continue;
      const inMenu = !!entry.closest('.navbar, nav, header, [role="navigation"]');
      if (/^\/login(?:\.php)?\/?$/i.test(target.pathname)) return false;
      if (/^\/logout(?:\.php)?\/?$/i.test(target.pathname)) {
        exit = true;
        if (inMenu) menuExit = true;
        // 移动版的顶部栏也可能只有站内信计数与退出链接，两项需要在同一个小区块内。
        const bar = entry.parentElement;
        if (!bar || bar.tagName === 'BODY' || Park.html.text(bar).length > 160) continue;
        for (const item of bar.querySelectorAll('a[href]')) {
          if (!/^[（(]\s*\d+\s*[）)]$/.test(Park.html.text(item))) continue;
          const mailbox = Park.url.site(this, item.getAttribute('href'), url);
          if (mailbox && this.siteUrl(mailbox) && /^\/(?:my_)?(?:mail|inbox|messages?)\.php$/i.test(mailbox.pathname))
            mobileExit = true;
        }
      }
    }
    if (menuExit || mobileExit) return true;
    // 单独的正文链接或退出字样不足以确认登录。只匹配账号区域的固定文案，不读取或返回 IP 等记录。
    if (home) {
      const text = visible.replace(/\s+/g, '');
      const history = /最[后後]登[录錄入]本站的?[时時][间間]/.test(text);
      const devices = /[帐账帳賬][号號]在其[它他][设設][备備]登[录錄入]情[况況]/.test(text);
      const messages = /[您你]已[经經]?有\d+[个個条條]?新(?:消息|訊息)/.test(text);
      if (history && devices && (exit || messages)) return true;
    }
    return null;
  },
  linkPatterns: ['91porn\\.com/view_video\\.php\\?(?:[^#]*&)?viewkey=([a-zA-Z0-9]{5,64})(?:&|#|$)'],
  idPattern: '^[a-zA-Z0-9]{5,64}$', idExample: '402751768',
  defaultFeed: 'recommend', feeds: [{key: 'recommend', label: '推荐'}, {key: 'categories', label: '分类', directory: {option: 'category', mode: 'page'}, options: [{key: 'category', label: '分类', default: 'category=rf&viewtype=basic', dynamic: true, values: []}]}], searchHint: '搜索作品名或标签', BASE: 'https://91porn.com',
  async filterOptions(req) {
    if (req.scope !== 'feed' || req.feed !== 'categories' || req.filter !== 'category') return [];
    const {doc} = await this.getPage(this.BASE + '/v.php?category=rf&viewtype=basic'), seen = new Set(), values = [];
    for (const a of doc.querySelectorAll('.navbar a[href],nav a[href]')) {
      let u;
      try { u = new URL(a.getAttribute('href'), this.BASE); } catch (_) { continue; }
      const label = Park.html.text(a);
      if (!this.siteUrl(u) || u.pathname !== '/v.php' || !/^(?:ori|hot|top|long|longer|tf|rf|hd|md|mf)$/.test(u.searchParams.get('category') || '') || !label) continue;
      const params = new URLSearchParams({category: u.searchParams.get('category'), viewtype: 'basic'});
      if (u.searchParams.get('m') === '-1') params.set('m', '-1');
      const value = params.toString(); if (!seen.has(value)) {seen.add(value); values.push({value, label});}
    }
    if (!values.length) throw Park.error('PARSE', '分类列表解析失败'); return values;
  },
  validId(id) {
    const value = String(id);
    if (!/^[a-zA-Z0-9]{5,64}$/.test(value)) throw Park.error('NOT_FOUND', '影片编号无效');
    return value;
  },
  siteUrl(u) { return u.protocol === 'https:' && u.hostname === '91porn.com' && !u.port && !u.username && !u.password && !u.hash; },
  sameListing(u, base, kind) {
    if (!u || !this.siteUrl(u) || u.pathname !== base.pathname) return false;
    const keys = kind === 'search' ? ['search_type', 'search_id'] : ['category', 'm'];
    return keys.every(k => u.searchParams.getAll(k).length <= 1 && u.searchParams.get(k) === base.searchParams.get(k));
  },
  mediaSource(value, type) {
    if (typeof value !== 'string' || !value.trim() || value.length > 8192 || /[\\#\x00-\x1f]/.test(value)) return null;
    try {
      const u = new URL(value.trim(), this.BASE + '/');
      if (!Park.url.parse(u.href, u.href, [u.hostname]) || /\.(?:internal|lan|home|test|invalid)$/.test(u.hostname) ||
          [...u.searchParams.keys()].some(k => /^(?:__cf_|cf_clearance|auth(?:orization)?|password|cookie|csrf|session(?:id)?|access_token|refresh_token)/i.test(k))) return null;
      // Match an ad host or path component, not words containing "ad",
      // arbitrary signed query strings or the duration of a short work.
      if (/^(?:ads?|adverts?|advertisements?|pre[-_]?roll)\./i.test(u.hostname) ||
          /(?:^|\/)(?:ads?|adverts?|advertisements?|pre[-_]?roll)(?:[.\/_-]|$)/i.test(decodeURIComponent(u.pathname))) return null;
      const mime = String(type || '').split(';')[0].trim().toLowerCase();
      if (/\.m3u8$/i.test(u.pathname)) return {url: u.href, format: 'hls'};
      if (/\.(?:mp4|m4v)$/i.test(u.pathname)) return {url: u.href};
      // A stream endpoint may have no extension or be served by a PHP handler.
      // Only the player's explicit media type can identify these endpoints.
      if (/\.[a-z0-9]{1,8}$/i.test(u.pathname) && !/\.php$/i.test(u.pathname)) return null;
      if (/^(?:application\/(?:vnd\.apple\.mpegurl|x-mpegurl)|audio\/x-mpegurl)$/.test(mime))
        return {url: u.href, format: 'hls'};
      return mime === 'video/mp4' ? {url: u.href} : null;
    } catch (_) { return null; }
  },
  async readPage(url, mode = 'auto') {
    const r = await this.http.get(url, {timeout: 30000, document: true, mode});
    if (r.status === 401) throw Park.error('LOGIN_REQUIRED', '需要登录');
    if (r.status === 404) throw Park.error('NOT_FOUND', '影片不存在');
    if (!r.ok) throw Park.error('HTTP', '成人视频请求失败', {status: r.status});
    let final;
    try { final = new URL(r.url || url); } catch (_) {}
    if (!final || !this.siteUrl(final)) throw Park.error('BLOCKED', '站点需要在浏览器中确认后访问');
    if (r.body.length > 4 * 1024 * 1024) throw Park.error('LIMIT', '影片页面过大');
    return {html: r.body, doc: Park.html.parse(r.body), url: r.url || url, transport: r.transport};
  },
  async getPage(url, mode = 'auto') {
    const page = await this.readPage(url, mode);
    const {html, doc} = page;
    if (!doc.querySelector('a[href*="view_video.php"], #videodetails') &&
        (/at least 18 years|请确认您已满|請確認您已滿|cf-chl-|challenge-platform\/h\/[bg]\/orchestrate/i.test(html) ||
         doc.querySelector('form#challenge-form, .g-recaptcha, .cf-turnstile')))
      throw Park.error('CONFIRM_REQUIRED', '站点需要在浏览器中确认后访问', {url});
    return page;
  },
  recentWorks: Park.utils.lruMap(8),
  async workSession(url) {
    const cookies = await this.cookies.get(url);
    const names = Object.keys(cookies).sort();
    return names.length ? Park.crypto.sha256Hex(JSON.stringify(names.map(k => [k, cookies[k]]))) : '';
  },
  async recentWork(id, url) {
    const entry = this.recentWorks.get(id);
    if (!entry) return;
    const age = Date.now() - entry.time;
    if (age >= 0 && age < 60000 && entry.session === await this.workSession(url)) return entry;
    this.recentWorks.delete(id);
  },
  async workPage(id, mode) {
    const url = this.BASE + '/view_video.php?viewkey=' + this.validId(id);
    // 已有站点会话时，让 WebKit 带着本站 Cookie 和登录时的浏览器标识打开详情。
    // 原生请求即便只拿到未渲染的页面也可能是 HTTP 200，自动回退不会触发。
    // 不重复请求同一作品，避免消耗原站的观看额度。Cookie 存在不代表已登录。
    const session = await this.workSession(url);
    if (!mode) mode = session ? 'browser' : 'auto';
    const page = await this.getPage(url, mode);
    const final = new URL(page.url);
    if (/^\/login(?:\.php)?\/?$/i.test(final.pathname)) throw Park.error('LOGIN_REQUIRED', '需要登录');
    if (page.doc.querySelector('#challenge-form, #cf-challenge-running, #challenge-stage'))
      throw Park.error('CONFIRM_REQUIRED', '站点需要在浏览器中确认后访问', {url: page.url});
    if (final.pathname !== '/view_video.php' || final.searchParams.getAll('viewkey').length !== 1 ||
        final.searchParams.get('viewkey') !== id) throw Park.error('PARSE', '成人视频详情解析失败');
    this.checkWorkAccess(page.doc, url);
    return {...page, session};
  },
  workExcluded: 'template, [hidden], .hidden, .d-none, [aria-hidden="true"], .modal, nav, footer, .comment-body, .comments, .thumbnail, .video-item, .related, #related, .related-videos, .recommendations, #recommendations, .recommended, aside, .ad, .ads, [data-ad], .advert, .advertisement, .preroll, .vjs-ad-container, #v_desc',
  visibleWorkNode(node) {
    if (node.closest(this.workExcluded)) return false;
    for (let el = node; el; el = el.parentElement) {
      if (/(?:display\s*:\s*none|visibility\s*:\s*hidden)/i.test(el.getAttribute('style') || '')) return false;
    }
    return true;
  },
  checkWorkAccess(doc, url) {
    // 同一详情地址也会返回登录、观看额度或下架提示。不要把标题、评论或登录弹窗当成权限提示。
    for (const field of doc.querySelectorAll('form[action*="login"] input[type="password"]')) {
      if (this.visibleWorkNode(field)) throw Park.error('LOGIN_REQUIRED', '需要登录');
    }
    for (const wall of doc.querySelectorAll('.paywall, [data-paywall]')) {
      if (this.visibleWorkNode(wall)) throw Park.error('BLOCKED', '访问受限，请在原站检查权限', {status: 403});
    }
    for (const section of doc.querySelectorAll('[id="videodetails"], main, [role="main"], .container, .alert, .alert-danger, .alert-warning, [role="alert"], .well')) {
      if (section.closest('.well') && section.querySelector('a[href*="view_video.php"]')) continue;
      if (section.closest('form') || !this.visibleWorkNode(section)) continue;
      const copy = section.cloneNode(true);
      for (const node of copy.querySelectorAll(this.workExcluded + ', script, style, form, h1, h2, h3, h4, .video-title, .well, video')) node.remove();
      for (const node of copy.querySelectorAll('[style]')) if (!this.visibleWorkNode(node)) node.remove();
      const text = Park.html.text(copy);
      if (/请确认您已满|請確認您已滿|confirm (?:that )?you are at least 18 years/i.test(text))
        throw Park.error('CONFIRM_REQUIRED', '站点需要在浏览器中确认后访问', {url});
      if (/(?:视频|影片|視頻)(?:已被|已|被)?(?:刪除|删除|移除|下架|不存在)|\b(?:video|clip) (?:has been |was |is )?(?:deleted|removed|not found)\b/i.test(text))
        throw Park.error('NOT_FOUND', '影片不存在');
      if (/(?:超[过過]|[达達]到|用完).{0,20}(?:观看|觀看|每日|今天|播放).{0,12}(?:上限|限制|[额額]度)|\b(?:daily|viewing) limit (?:has been )?(?:reached|exceeded)\b/i.test(text))
        throw Park.error('BLOCKED', '访问受限，请在原站检查权限', {status: 403});
      if (/(?:付[费費]|[购購][买買]|[会會][员員]|VIP).{0,8}(?:[观觀]看|播放|[专專]享)|(?:[请請]先|需要|必[须須])(?:付[费費]|[购購][买買])|members? only|payment required|subscribe to watch/i.test(text))
        throw Park.error('BLOCKED', '访问受限，请在原站检查权限', {status: 403});
      if (/(?:[请請]先|需要|必[须須])登[录錄陆入].{0,24}(?:[观觀]看|播放)|\bplease (?:log|sign) in to (?:watch|view)\b/i.test(text) ||
          (/\bguests?\b/i.test(text) && /\bcan watch videos?\b/i.test(text) &&
           /\bonly\b/i.test(text) && /\bdays?\b/i.test(text) && /\bfor free\b/i.test(text) &&
           /\bplease log in or\b/i.test(text) && /\bregister\b/i.test(text)))
        throw Park.error('LOGIN_REQUIRED', '需要登录');
    }
  },
  cards(doc) {
    const items = [], seen = new Set();
    for (const a of doc.querySelectorAll('a[href*="view_video.php"]')) {
      const link = Park.url.site(this, a.getAttribute('href'), this.BASE);
      const id = link?.searchParams.get('viewkey');
      if (link?.pathname !== '/view_video.php' || !/^[a-zA-Z0-9]{5,64}$/.test(id || '') || seen.has(id)) continue;
      const c = a.closest('.well, .thumbnail, .video-item') || a;
      const img = a.querySelector('img') || c.querySelector('img');
      const title = Park.html.text(c.querySelector('.video-title')) || a.getAttribute('title') ||
        img?.getAttribute('title') || img?.getAttribute('alt') || Park.html.text(a);
      const cover = ['data-src', 'data-original', 'data-lazy-src', 'src']
        .map(key => Park.url.parse(img?.getAttribute(key), this.BASE)?.href).find(Boolean);
      // 插入的推广卡会复用真实影片链接，但封面属于另一影片；必须在去重前排除。
      const videoId = /playvthumb_(\d+)/.exec(c.querySelector('[id^="playvthumb_"]')?.getAttribute('id') || '')?.[1];
      const coverId = /\/thumb\/(\d+)\./.exec(cover || '')?.[1];
      if (videoId && coverId && videoId !== coverId) continue;
      if (!title?.trim() || !cover) continue;
      seen.add(id); items.push({id, title, cover, coverAspect: 16/9, duration: Park.html.text(c.querySelector('.duration'))});
    }
    return items;
  },
  async listing(url, req, kind) {
    const page = Math.max(1, Math.floor(Number(req.page) || 1)), base = new URL(url);
    // Rebuild the URL from the validated query; never navigate to a supplied cursor.
    const target = new URL(url);
    if (page > 1) target.searchParams.set('page', String(page));
    if (req.cursor) {
      const next = Park.url.site(this, req.cursor, this.BASE);
      if (!this.sameListing(next, base, kind) || next.searchParams.get('page') !== String(page))
        throw Park.error('CONFIG', '分页链接无效');
    }
    const {doc, url: finalUrl} = await this.getPage(target.href);
    const actual = new URL(finalUrl);
    if (/\/login(?:\.php)?\/?$/i.test(actual.pathname)) throw Park.error('LOGIN_REQUIRED', '需要登录');
    if (!this.sameListing(actual, base, kind) || Number(actual.searchParams.get('page') || 1) !== page)
      throw Park.error('PARSE', '视频列表地址无效');
    const items = this.cards(doc);
    if (!items.length) {
      const text = Park.html.text(doc.querySelector('body'));
      if (/搜索.{0,12}(?:太快|频繁|頻繁)|请稍后再试|too many requests|try again later/i.test(text))
        throw Park.error('BLOCKED', '请求过于频繁，请稍后重试');
      if (/请先登[录陆]|請先登入|please (?:log|sign) in to search/i.test(text))
        throw Park.error('LOGIN_REQUIRED', '需要登录');
      if (kind === 'search' && /没有(?:找到|搜索到|搜到|相关视频|结果)|沒有(?:找到|搜尋到|相關影片|結果)|未找到|无搜索结果|no (?:matching )?(?:videos|results) (?:were )?found|(?:找到|共)\s*0\s*(?:个|条|部)/i.test(text))
        return {items, page, hasNext: false};
      throw Park.error('PARSE', '站点返回了无效结果');
    }
    let cursor;
    for (const a of doc.querySelectorAll('a[href]')) {
      const u = Park.url.site(this, a.getAttribute('href'), finalUrl);
      if (!u || !this.siteUrl(u) || u.pathname !== base.pathname || u.searchParams.get('page') !== String(page + 1)) continue;
      if (this.sameListing(u, base, kind) || [...u.searchParams.keys()].every(k => k === 'page')) {
        target.searchParams.set('page', String(page + 1));
        cursor = target.href;
        break;
      }
    }
    return {items, page, hasNext: !!cursor, cursor};
  },
  async feed(key, req) {
    if (key === 'categories') {
      const value = String(req.options?.category || 'category=rf&viewtype=basic');
      if (!/^category=(?:ori|hot|top|long|longer|tf|rf|hd|md|mf)&viewtype=basic(?:&m=-1)?$/.test(value)) throw Park.error('CONFIG', '筛选参数无效');
      return this.listing(this.BASE + '/v.php?' + value, req, 'feed');
    }
    if (key !== 'recommend') throw Park.error('CONFIG', '未知视频列表');
    return this.listing(this.BASE + '/v.php?category=rf&viewtype=basic', req, 'feed');
  },
  async search(req) {
    const keyword = String(req.keyword || '').trim();
    if (!keyword) return {items: [], page: 1, hasNext: false};
    return this.listing(this.BASE + '/search_result.php?search_type=search_videos&search_id=' + encodeURIComponent(keyword), req, 'search');
  },
  commentVideoId(detail) {
    return /show_comments2\.php\?VID=(\d+)/.exec(detail.html)?.[1] ||
      [...detail.doc.querySelectorAll('[id="VID"], input[name="VID"]')]
        .map(n => n.getAttribute('value') || Park.html.text(n)).find(v => /^\d+$/.test(v));
  },
  rememberWork(id, page, sources) {
    const vid = this.commentVideoId(page);
    const maxPage = Number(/\bmax_page["']?\s*[:=]\s*["']?(\d+)/.exec(page.html)?.[1]);
    // 不保留整个文档或 Cookie。浏览器可能持有一次性播放选择，必须继续由宿主核对。
    const native = page.transport === 'native' && !page.session;
    const entry = {time: Date.now(), session: page.session, vid, maxPage,
      sources: native ? sources : undefined, browser: page.transport === 'browser'};
    if (vid && page.doc.querySelector('.comment-divider .comment-body[id]')) {
      const rows = [...page.doc.querySelectorAll('.comment-divider')];
      if (rows.length <= 40) {
        const inline = rows.map(row => row.outerHTML).join('');
        if (inline.length <= 128 * 1024) entry.inline = inline;
      }
    }
    this.recentWorks.set(id, entry);
    return entry;
  },
  async comments(value, req = {}) {
    const work = this.validId(value), page = Math.max(1, Math.floor(Number(req.page) || 1));
    if (req.parentId || (req.sort && req.sort !== 'default')) throw Park.error('UNSUPPORTED', '评论暂不支持此操作');
    const url = this.BASE + '/view_video.php?viewkey=' + work;
    let entry = await this.recentWork(work, url), doc;
    if (!entry?.vid) {
      const detail = await this.workPage(work);
      entry = this.rememberWork(work, detail, this.workMedia(detail).sources);
      doc = detail.doc;
    } else if (page === 1 && entry.inline) {
      doc = Park.html.parse(entry.inline);
    }
    const {vid, maxPage} = entry;
    if (!vid) throw Park.error('PARSE', '评论数据无效');
    const items = [], seen = new Set();
    // 详情页只内嵌第一页。独立接口有时只返回脚本，改读原站已渲染的同一作品评论。
    if (page !== 1 || !doc?.querySelector('.comment-divider .comment-body[id]')) {
      const response = this.http.ensureOk(await this.http.get(this.BASE + '/show_comments2.php', {params: {VID: vid, start: page, comment_per_page: 20}, headers: {Referer: url}}));
      doc = Park.html.parse(response.body);
      if (page === 1 && !entry.browser && maxPage >= 1 && !doc.querySelector('.comment-body') && doc.querySelector('script')) {
        const rendered = await this.workPage(work, 'browser');
        if (this.commentVideoId(rendered) !== vid) throw Park.error('PARSE', '评论数据无效');
        doc = rendered.doc;
      }
    }
    for (const row of doc.querySelectorAll('.comment-divider')) {
      const content = row.querySelector('.comment-body[id]'), id = /^comment_format_(\d+)$/.exec(content?.id || '')?.[1];
      if (!id || seen.has(id)) continue;
      const copy = content.cloneNode(true), quotes = [];
      for (const quote of copy.querySelectorAll('.comment_quote')) {quotes.push({type: 'quote', text: Park.html.text(quote)}); quote.remove();}
      // 原站把举报、回复操作放在正文末尾，不能展示成用户发表的链接。
      for (const a of copy.querySelectorAll('a[href]')) {
        const href = a.getAttribute('href') || '';
        const target = Park.comments.url(href, url);
        const parsed = target ? new URL(target) : null;
        if (/javascript:|comment_reply/i.test(href) || (parsed?.origin === this.BASE && parsed.pathname === '/report.php' && parsed.searchParams.get('COMID') === id)) a.remove();
      }
      const body = [...quotes.filter(q => q.text), ...Park.comments.html(copy.innerHTML, url)];
      if (!body.length) continue;
      const author = row.querySelector('td > a'); seen.add(id);
      items.push({id, author: {name: Park.html.text(author), url: Park.comments.url(author?.getAttribute('href'), url)}, body});
    }
    if (doc.querySelector('.comment-body') && !items.length) throw Park.error('PARSE', '评论数据无效');
    if (!items.length && !(Number.isFinite(maxPage) && page > maxPage)) throw Park.error('PARSE', '评论数据无效');
    let previous = [];
    if (req.cursor) {let state; try {state = JSON.parse(req.cursor);} catch (_) {} if (!state || state.work !== work || state.page !== page || !Array.isArray(state.ids)) throw Park.error('CONFIG', '评论参数无效'); previous = state.ids;}
    const fresh = items.filter(item => !previous.includes(item.id)), hasNext = fresh.length > 0 && Number.isFinite(maxPage) && page < maxPage;
    return {items: fresh, page, hasNext, cursor: hasNext ? JSON.stringify({work, page: page + 1, ids: [...previous, ...fresh.map(x => x.id)]}) : null};
  },
  // Decode only a single literal source declaration in this work's player.
  // The Apple one-shot handoff contains the same expression without HTML.
  declaredMedia(doc, html, player) {
    const literal = /^\s*document\.write\(\s*strencode2\(\s*(["'])((?:%[0-9a-f]{2})+)\1\s*\)\s*\)\s*;?\s*$/i;
    const maxEncoded = 16384, maxStatement = 16500;
    let encoded = html.length <= maxStatement ? literal.exec(html)?.[2] : null;
    if (!encoded) {
      const root = player?.closest('video-js, .video-js, #vid, #player') || player;
      for (const script of doc.querySelectorAll('script:not([src])')) {
        if (script.closest('form, a, .vjs-ad-playing, .vjs-ad-loading, .vjs-ad-resuming') || !this.visibleWorkNode(script)) continue;
        if (!/^(?:(?:text|application)\/javascript)?$/i.test(script.getAttribute('type')?.trim() || '')) continue;
        const owner = script.closest('video, video-js, .video-js');
        if (owner && owner !== player && owner !== root) continue;
        const sibling = root && script.parentElement === root.parentElement &&
          (script.parentElement?.matches('main, [role="main"]') ||
           script.previousElementSibling === root || script.nextElementSibling === root);
        if (!root?.contains(script) && !script.closest('#videodetails') && !sibling) continue;
        const code = script.textContent || '';
        if (code.length > maxStatement) continue;
        const block = literal.exec(code);
        if (!block) continue;
        if (encoded) return [];
        encoded = block[2];
      }
    }
    if (!encoded || encoded.length > maxEncoded) return [];
    const fragment = encoded.replace(/%([0-9a-f]{2})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)));
    if (!/^(?:\s*<source\s+[^<>]+>)+\s*$/i.test(fragment)) return [];
    return [...Park.html.parse(fragment).querySelectorAll('source[src]')].filter(node => this.visibleWorkNode(node));
  },
  // 共用同一个主播放器判定。移动版 Video.js 会把原 id 移到外层 div，
  // 也可能在初始文档中只有静态 source 片段，还没有 video 节点。
  workMedia({doc, html}) {
    const meta = key => doc.querySelector('meta[property="og:' + key + '"]')?.getAttribute('content')?.trim();
    const headings = [...doc.querySelectorAll('main h1, [role="main"] h1, h1.video-title, #video-title')]
      .filter(n => this.visibleWorkNode(n) && !n.closest('a, form'));
    const heading = headings.length === 1 ? Park.html.text(headings[0]) : '';
    const belongsToPlayer = n => {
      if (n.closest(this.workExcluded + ', form, .well a') ||
          n.querySelector('video')) return false;
      // Video.js can hide its own tech element while the player is visible.
      const shell = n.parentElement;
      if (!n.matches('video') || !shell?.matches('video-js,.video-js')) return this.visibleWorkNode(n);
      return this.visibleWorkNode(shell) && !/display\s*:\s*none/i.test(n.getAttribute('style') || '');
    };
    const candidates = [...doc.querySelectorAll('video, video-js')];
    const videos = candidates.filter(belongsToPlayer);
    const mainPlayer = '#videodetails, #vid, #player, #vid_html5_api, #player_html5_api';
    const primary = videos.filter(n => n.closest(mainPlayer));
    const sole = !primary.length && videos.length === 1 && videos[0];
    const main = sole && sole.closest('main, [role="main"]');
    const titledWork = heading && main && main === headings[0].closest('main, [role="main"]');
    // Mobile layouts can put the Video.js wrapper and the title in siblings.
    const separatePlayer = sole && sole.closest('video-js, .video-js, video[controls]') &&
      [...doc.querySelectorAll('#videodetails h1, #videodetails h2, #videodetails h3, #videodetails h4, #videodetails .video-title')]
        .some(n => this.visibleWorkNode(n) && Park.html.text(n));
    const selectedPlayer = primary.length === 1 ? primary[0] :
      (sole && (meta('title') || titledWork || separatePlayer || (heading && sole.closest('.video-js'))) ? sole : null);
    const shellFor = n => n.closest('video-js, .video-js') || n;
    const player = selectedPlayer && !videos.some(n => n !== selectedPlayer && shellFor(n) === shellFor(selectedPlayer))
      ? selectedPlayer : null;
    const sources = [];
    // A retired ad can remain in the DOM after the movie has started.
    // WebKit marks inactive videos hidden in the detached snapshot.
    const preroll = doc.documentElement?.getAttribute('data-eroko-91-preroll') === '1' || candidates.some(n => {
      if (n.querySelector('video') || n.closest('form, [contenteditable], .modal, .comment-body, .comments, .thumbnail, .well a, .video-item, aside, .related, #related, .related-videos, .recommendations, .recommended, #recommendations, nav, footer, #v_desc, [hidden], [aria-hidden="true"], .hidden, .d-none, template, iframe')) return false;
      const active = n.closest('.vjs-ad-playing, .vjs-ad-loading, .vjs-ad-resuming');
      if (active && n === player) return true;
      if (!active && !(n.closest('.ad, .ads, .advert, .preroll, .advertisement, [data-ad], .vjs-ad-container') &&
          (n.closest('.vjs-ad-container, #videodetails') || player && shellFor(player).contains(n)))) return false;
      for (let el = n; el; el = el.parentElement) {
        if (/(?:display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0(?:\.0+)?\s*(?:!important\s*)?(?:;|$))/i.test(el.getAttribute('style') || '')) return false;
      }
      return true;
    });
    const work = {player, sources, meta, heading, preroll};
    if (preroll || (!player && videos.length)) return work;
    const children = player ? [...player.querySelectorAll('source')].filter(node => node.parentElement === player) : [];
    let configured = [];
    const setup = player?.closest('video[data-setup],video-js[data-setup],.video-js[data-setup]')?.getAttribute('data-setup');
    if (setup && setup.length <= 32768) {
      let options;
      try { options = JSON.parse(setup); } catch (_) {}
      if (Array.isArray(options?.sources)) configured = options.sources.slice(0, 8);
    }
    // Compare addresses independently of MIME. Only mediaSource can authorize
    // an actual playback URL. Never revive a marked ad through another field.
    const address = value => {
      if (typeof value !== 'string' || !value || value.length > 8192) return null;
      try { return new URL(value.trim(), this.BASE + '/').href; } catch (_) { return null; }
    };
    const ads = new Set();
    for (const source of configured) {
      if (source?.ad === true || source?.isAd === true || source?.preroll === true) ads.add(address(source.src));
    }
    for (const child of children) {
      if (child.matches('[data-ad], .ad, .ads, .advert, .advertisement, .preroll')) {
        for (const attr of ['src', 'data-src']) ads.add(address(child.getAttribute(attr)));
      }
    }
    const add = (value, type) => {
      const item = this.mediaSource(value, type);
      if (item && !ads.has(item.url) && sources.length < 8 && !sources.some(s => s.url === item.url)) sources.push(item);
    };
    // Video.js can replace the tech's src with a temporary preroll. Never
    // offer the conflicting address as another quality of the main work.
    for (const node of this.declaredMedia(doc, html, player)) add(node.getAttribute('src'), node.getAttribute('type'));
    if (!player || sources.length) return work;
    for (const node of children) {
      if (node.closest(this.workExcluded) ||
          /(?:display\s*:\s*none|visibility\s*:\s*hidden)/i.test(node.getAttribute('style') || '')) continue;
      for (const attr of ['src', 'data-src']) add(node.getAttribute(attr), node.getAttribute('type'));
    }
    for (const source of configured) add(source?.src, source?.type);
    if (!sources.length) add(player.getAttribute('data-src'), player.getAttribute('type'));
    if (!sources.length) add(player.getAttribute('src'), player.getAttribute('type'));
    // WebKit projects the selected work onto video.src. Prefer it only
    // when corroborated by the same player's eligible sources. A stale
    // declaration may still precede the selected address on older clients.
    const selected = address(player.getAttribute('src'));
    const index = sources.findIndex(item => item.url === selected);
    if (index > 0) sources.unshift(...sources.splice(index, 1));
    return work;
  },
  async detail(id, preview) {
    id = this.validId(id);
    this.recentWorks.delete(id);
    const url = this.BASE + '/view_video.php?viewkey=' + id, page = await this.workPage(id);
    const {doc} = page, {player, sources, meta, heading, preroll} = this.workMedia(page);
    const card = preview?.id === id ? preview : null;
    const hasMedia = !!(player || sources.length || preroll);
    const title = Park.html.text(doc.querySelector('#videodetails h4, #videodetails h1')) ||
      Park.html.text(doc.querySelector('#videodetails h2, #videodetails h3, #videodetails .video-title')) ||
      ((doc.querySelector('#videodetails') || hasMedia) && meta('title')) ||
      (hasMedia && heading) ||
      (hasMedia && typeof card?.title === 'string' && card.title.trim()) ||
      (hasMedia && Park.html.text(doc.querySelector('title')));
    if (!title) throw Park.error('PARSE', '成人视频详情解析失败');
    // 缓存卡片、历史记录和直接链接可能没有预览。封面不决定作品是否可读。
    const cover = [player?.getAttribute('poster'), meta('image'), card?.cover]
      .map(raw => typeof raw === 'string' && !raw.includes('#') && Park.url.parse(raw.trim(), url)?.href)
      .find(Boolean);
    this.rememberWork(id, page, sources);
    return {id, title, cover, coverAspect: 16/9, url, description: Park.html.text(doc.querySelector('#v_desc')),
      authors: [Park.html.text(doc.querySelector('#videodetails-content a[href*="UID="] .title'))].filter(Boolean),
      tags: [], related: this.cards(doc).filter(i => i.id !== id)};
  },
  async videos(id) {
    id = this.validId(id);
    const referer = this.BASE + '/view_video.php?viewkey=' + id;
    const entry = await this.recentWork(id, referer);
    let sources = entry?.sources;
    if (sources?.length) {
      // 仅供紧随详情的一次播放使用，重新打开和失效重试必须获取新地址。
      entry.sources = undefined;
    } else {
      this.recentWorks.delete(id);
      const page = await this.workPage(id);
      sources = this.workMedia(page).sources;
      if (sources.length && this.commentVideoId(page)) this.rememberWork(id, page);
    }
    if (!sources.length) throw Park.error('UNSUPPORTED', '此影片暂无可用播放地址');
    return sources.map((item, i) => ({...item, quality: 0,
      label: sources.length === 1 ? '原画' : (item.format === 'hls' ? 'HLS ' : 'MP4 ') + (i + 1),
      preferred: i === 0, headers: {Referer: referer}}));
  },
});

// 更新订阅维度由本站插件声明，保留原有浏览入口。
Park.enableUpdateSubscriptions(Park.__pending, {"dimensions":[{"key":"search","label":"搜索关键词","hint":"输入作品、作者或话题关键词"},{"key":"filter","label":"标签或作者筛选","hint":"从详情页标签菜单添加"}]});
