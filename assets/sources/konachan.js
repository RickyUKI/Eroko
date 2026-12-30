// Konachan.com · Moebooru. Keep the website's ordering separate from ID order.
(() => {
  const origin = 'https://konachan.com';
  const domains = ['konachan.com'];
  const pageSize = 20;
  const sorts = [
    {value: 'latest', label: '最新上传'},
    {value: 'date', label: '官网排序'},
    {value: 'score', label: '最高评分'},
  ];
  const rating = {key: 'rating', label: '站点分级', default: '', values: [
    {value: '', label: '全部'}, {value: 'safe', label: 'Safe'},
    {value: 'questionable', label: 'Questionable'}, {value: 'explicit', label: 'Explicit'},
  ]};
  const commonFilters = {score: {range: true}};
  const sortOption = {key: 'sort', label: '排序', default: 'latest', values: sorts};
  const rankings = [
    {key: 'daily', label: '日榜', path: '/post/popular_by_day.json'},
    {key: 'weekly', label: '周榜', path: '/post/popular_by_week.json'},
    {key: 'monthly', label: '月榜', path: '/post/popular_by_month.json'},
  ];
  const invalid = () => Park.error('PARSE', '媒体数据无效');
  const idPattern = /^[1-9]\d{0,11}$/;
  const validId = value => {
    if (!idPattern.test(String(value))) throw Park.error('NOT_FOUND', '作品编号无效');
    return String(value);
  };

  function imageUrl(raw) {
    if (typeof raw !== 'string' || !/^(?:https:\/\/|\/)/i.test(raw) || /[\x00-\x1f\\]/.test(raw)) return '';
    try {
      const url = new URL(raw, origin);
      return url.pathname === '/' ? '' : Park.url.parse(url.href, origin, domains)?.href || '';
    } catch (_) { return ''; }
  }

  function item(post) {
    if (!idPattern.test(String(post?.id))) throw invalid();
    if (post.status === 'deleted' || post.status === 'private' || post.private === true) return null;
    const id = String(post.id);
    const tags = String(post.tags || '').split(/\s+/).filter(Boolean);
    // Keep the site's tagging request searchable, but don't use it as the work's name.
    const title = tags.filter(tag => !/^tagme$/i.test(tag)).slice(0, 8).join(' ');
    const time = new Date(Number(post.created_at) * 1000);
    return {
      id, title: title || 'Konachan.com #' + id,
      url: origin + '/post/show/' + id, pages: 1,
      cover: imageUrl(post.preview_url) || imageUrl(post.sample_url) || imageUrl(post.jpeg_url) || imageUrl(post.file_url),
      coverAspect: post.preview_width > 0 && post.preview_height > 0 ? post.preview_width / post.preview_height : 1,
      uploaded: post.created_at && Number.isFinite(time.getTime()) ? time.toISOString() : undefined,
      description: [post.rating && 'rating:' + post.rating, Number.isFinite(post.score) && 'score:' + post.score].filter(Boolean).join('\n'),
      tags: tags.map(name => ({name, keyword: name})),
    };
  }

  // Post lists already contain the public fields needed by detail and chapter.
  // Keep two pages at most, in this plugin instance only. Never cache a challenge.
  const recent = new Map();
  function listingItem(post) {
    const entry = item(post);
    const id = String(post.id);
    recent.delete(id);
    if (!entry?.cover || !['s','q','e'].includes(post.rating)) return null;
    if (imageUrl(post.file_url) || imageUrl(post.jpeg_url)) {
      if (recent.size >= pageSize * 2) recent.delete(recent.keys().next().value);
      const {tags, rating, score, created_at, preview_url, sample_url, preview_width, preview_height,
        file_url, jpeg_url, width, height, jpeg_width, jpeg_height} = post;
      recent.set(id, {expires: Date.now() + 60000, post: {id, tags, rating, score, created_at,
        preview_url, sample_url, preview_width, preview_height, file_url, jpeg_url, width, height, jpeg_width, jpeg_height}});
    }
    return entry;
  }

  function postPage(rows, page, hasNext) {
    const items = rows.map(listingItem).filter(Boolean);
    if (!items.length && rows.some(row => row.status !== 'deleted')) throw invalid();
    return {items, page, hasNext};
  }

  const source = {
    key: 'konachan', name: 'Konachan.com', version: '0.0.7', minAppVersion: '0.10.5',
    type: 'comic', category: 'illustration', language: 'en', color: '#A33445',
    homepage: origin + '/', description: '动漫壁纸图库，支持标签搜索、评分排序与原图',
    domains, network: {mode: 'auto', origin, vpnHint: true},
    imageNetwork: {mode: 'browser', origin, domains},
    imageHeaders: {Referer: origin + '/'},
    idPattern: idPattern.source, linkPatterns: ['^https://konachan\\.com/post/show/([1-9]\\d{0,11})(?:[/?#]|$)'],
    i18n: {
      'zh-Hant': {'动漫壁纸图库，支持标签搜索、评分排序与原图': '動漫桌布圖庫，支援標籤搜尋、評分排序與原圖', '最新上传': '最新上傳', '官网排序': '官網排序', '最高评分': '最高評分', '原图': '原圖'},
      ja: {'动漫壁纸图库，支持标签搜索、评分排序与原图': 'アニメ壁紙ギャラリー。タグ検索、評価順、原寸画像に対応', '最新上传': '新着順', '官网排序': '公式サイト順', '最高评分': '評価の高い順', '原图': '原寸画像'},
      ko: {'动漫壁纸图库，支持标签搜索、评分排序与原图': '애니메이션 배경화면 갤러리. 태그 검색, 점수순 정렬 및 원본 이미지 지원', '最新上传': '최신 업로드', '官网排序': '공식 사이트 순서', '最高评分': '높은 평점순', '原图': '원본 이미지'},
      en: {'动漫壁纸图库，支持标签搜索、评分排序与原图': 'Anime wallpapers with tag search, score sorting and original images', '最新上传': 'Latest uploads', '官网排序': 'Site order', '最高评分': 'Highest score', '原图': 'Original image'},
      es: {'动漫壁纸图库，支持标签搜索、评分排序与原图': 'Fondos de anime con búsqueda por etiquetas, orden por puntuación e imágenes originales', '最新上传': 'Últimas subidas', '官网排序': 'Orden del sitio', '最高评分': 'Mayor puntuación', '原图': 'Imagen original'},
      ru: {'动漫壁纸图库，支持标签搜索、评分排序与原图': 'Аниме-обои с поиском по тегам, сортировкой по рейтингу и оригиналами изображений', '最新上传': 'Новые загрузки', '官网排序': 'Порядок сайта', '最高评分': 'По рейтингу', '原图': 'Оригинал'},
      ar: {'动漫壁纸图库，支持标签搜索、评分排序与原图': 'معرض خلفيات أنمي يدعم البحث بالوسوم والترتيب حسب التقييم والصور الأصلية', '最新上传': 'أحدث الرفع', '官网排序': 'ترتيب الموقع', '最高评分': 'الأعلى تقييمًا', '原图': 'الصورة الأصلية'},
    },
    defaultFeed: 'latest',
    feeds: [
      {key: 'latest', label: '最新上传', commonFilters, options: [rating, sortOption]},
      ...rankings.map(({key, label}) => ({key, label})),
    ],
    searchCommonFilters: commonFilters,
    searchFilters: [rating, {key: 'sort', label: '排序', default: '', values: [{value: '', label: '默认'}, ...sorts]}],

    async rows(path, params) {
      // Start post reads in the same browser transport that owns their
      // one-shot handoff. A native-only challenge has no document to resume.
      const posts = path === '/post.json' || rankings.some(rank => rank.path === path);
      const options = posts ? {params, mode: 'browser'} : {params};
      const rows = await this.http.json(origin + path, options);
      if (!Array.isArray(rows)) throw invalid();
      return rows;
    },

    async searchSuggestions(keyword) {
      const match = /^(.*\s)?(-?)([^\s:*-][^\s:*]*)$/.exec(String(keyword || ''));
      if (!match) return [];
      const rows = await this.rows('/tag.json', {name_pattern: match[3].toLowerCase(), order: 'count', limit: 10});
      return rows.filter(row => typeof row?.name === 'string' && row.name.startsWith(match[3].toLowerCase())).slice(0, 10).map(row => ({
        keyword: (match[1] || '') + match[2] + row.name, label: row.name.replace(/_/g, ' '), subtitle: '',
      }));
    },

    // Only parse the site's JSON data. Keep the order of the visible list, excluding preloads.
    async sitePage(page, tags) {
      const html = await this.http.text(origin + '/post', {params: {page: page > 1 ? page : undefined, tags: tags || undefined}});
      if (!html || html.length > 4 * 1024 * 1024) throw invalid();
      const doc = Park.html.parse(html);
      const list = doc.querySelector('#post-list-posts');
      if (!list && /\bNobody here\b/i.test(doc.querySelector('#post-list')?.textContent || '')) {
        return {items: [], page, hasNext: false};
      }
      if (!list) throw invalid();
      const posts = new Map();
      for (const line of html.split('\n')) {
        const match = /^\s*Post\.register\((\{.*\})\);?\s*$/.exec(line);
        if (!match) continue;
        let row;
        try { row = JSON.parse(match[1]); } catch (_) { throw invalid(); }
        posts.set(String(row?.id), row);
      }
      const items = [];
      for (const node of list.querySelectorAll('li[id^="p"]')) {
        const id = node.getAttribute('id').slice(1);
        const row = posts.get(id);
        if (!row) throw invalid();
        const entry = listingItem(row);
        if (entry) items.push(entry);
      }
      if (!items.length) throw invalid();
      return {items, page, hasNext: !!doc.querySelector('a[rel="next"], link[rel="next"], #paginator a.next_page')};
    },

    async listing(req = {}, feed = false) {
      const filters = feed ? req.options : req.filters;
      const level = filters?.rating ?? '';
      const sort = filters?.sort || (feed ? 'latest' : '');
      if (!rating.values.some(o => o.value === level) || (sort && !sorts.some(o => o.value === sort))) {
        throw Park.error('CONFIG', '筛选参数无效');
      }
      const page = Math.max(1, Math.floor(Number(req.page) || 1));
      const text = String(feed ? '' : req.keyword || '').trim();
      const score = req.common?.score;
      const range = score && (score.min != null || score.max != null);
      const words = text.split(/\s+/).filter(word => word && !(level && /^-?rating:/i.test(word)) &&
        !(sort && /^-?order:/i.test(word)) && !(range && /^-?score:/i.test(word)));
      const suffix = [];
      if (level) suffix.push('rating:' + level);
      if (sort === 'latest') suffix.push('order:id_desc');
      if (sort === 'score') suffix.push('order:score');
      if (range) suffix.push('score:' + (score.min ?? '') + '..' + (score.max ?? ''));
      const load = async query => {
        const tags = [...query, ...suffix].join(' ');
        if (sort === 'date') return this.sitePage(page, tags);
        const rows = await this.rows('/post.json', {tags, limit: pageSize, page});
        return postPage(rows, page, rows.length >= pageSize);
      };
      // Only retry a plain phrase as a single tag if the exact search returned nothing.
      const phrase = /^[a-z0-9][a-z0-9-]*(?:\s+[a-z0-9][a-z0-9-]*)+$/i.test(text) && !/\b(?:or|and|not)\b/i.test(text);
      let joined = phrase && page > 1 && req.cursor === 'joined:' + page;
      let result = await load(joined ? [words.join('_')] : words);
      if (phrase && page === 1 && !result.items.length) {
        result = await load([words.join('_')]);
        joined = true;
      }
      if (joined && result.hasNext) result.cursor = 'joined:' + (page + 1);
      return result;
    },

    async feed(key, req) {
      if (key === this.defaultFeed) return this.listing(req, true);
      const rank = rankings.find(r => r.key === key);
      if (!rank) throw Park.error('CONFIG', '未知列表');
      // Each period is one complete list in the site's order, with no page cursor.
      const page = Math.max(1, Math.floor(Number(req?.page) || 1));
      if (page > 1) return {items: [], page, hasNext: false};
      return postPage(await this.rows(rank.path), page, false);
    },
    async search(req) { return this.listing(req); },

    async post(value) {
      const id = validId(value);
      const cached = recent.get(id);
      if (cached && cached.expires > Date.now()) return cached.post;
      recent.delete(id);
      const rows = await this.rows('/post.json', {tags: 'id:' + id, limit: 1});
      const post = rows.find(row => String(row?.id) === id);
      if (!post || post.status === 'deleted' || post.status === 'private' || post.private === true) {
        throw Park.error('NOT_FOUND', '内容不存在或已被删除');
      }
      return post;
    },
    async detail(value) {
      return {...item(await this.post(value)), chapters: [{id: '_', title: '原图', count: 1}]};
    },
    async chapter(value) {
      const post = await this.post(value);
      // Keep the original first. A valid URL can still fail during transfer or decoding.
      const original = imageUrl(post.file_url);
      const jpeg = imageUrl(post.jpeg_url);
      const url = original || jpeg;
      if (!url) throw Park.error('PARSE', '媒体数据不完整');
      const width = original ? post.width : post.jpeg_width || post.width;
      const height = original ? post.height : post.jpeg_height || post.height;
      const page = {url, width: Number(width) || undefined, height: Number(height) || undefined};
      const fallbacks = [jpeg, imageUrl(post.sample_url)].filter(u => u && u !== url);
      if (fallbacks.length) page.fallbacks = [...new Set(fallbacks)];
      return {pages: [page]};
    },
    async comments(value, req = {}) {
      const id = validId(value);
      if (req.parentId) return {items: [], hasNext: false};
      const page = Math.max(1, Math.floor(Number(req.page) || 1));
      const rows = await this.rows('/comment.json', {post_id: id, page});
      if (rows.some(c => !c?.id || String(c.post_id) !== id || typeof c.body !== 'string')) throw Park.error('PARSE', '评论数据无效');
      const items = rows.map(c => ({
        id: String(c.id), author: {name: String(c.creator || ''), url: idPattern.test(c.creator_id) ? origin + '/user/show/' + c.creator_id : undefined},
        body: Park.comments.text(c.body), date: typeof c.created_at === 'number' ? new Date(c.created_at * 1000).toISOString() : c.created_at,
      })).filter(c => c.body.length);
      return {items, hasNext: rows.length >= 25};
    },
  };
  Park.register(source);
})();
