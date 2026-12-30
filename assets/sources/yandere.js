/* yande.re：最新上传按作品编号倒序，官网排序沿用 /post 的展示顺序。 */
const yandereSorts = [
  {value: 'latest', label: '最新上传'},
  {value: 'date', label: '官网排序'}, // 兼容旧版保存的官网列表预设。
  {value: 'score', label: '最高评分'},
];

Park.register({
  i18n: {
    "zh-Hant": {"成人插画图库，支持评分排序、搜索与原图": "成人插畫圖庫，支援評分排序、搜尋與原圖", "最新上传": "最新上傳", "官网排序": "官網排序", "最高评分": "最高評分"},
    ja: {"成人插画图库，支持评分排序、搜索与原图": "成人イラストギャラリー。評価順・検索・原寸画像に対応", "最新上传": "新着順", "官网排序": "公式サイト順", "最高评分": "評価の高い順"},
    ko: {"成人插画图库，支持评分排序、搜索与原图": "성인 일러스트 갤러리, 점수순 정렬·검색·원본 이미지 지원", "最新上传": "최신 업로드", "官网排序": "공식 사이트 순서", "最高评分": "높은 평점순"},
    en: {"成人插画图库，支持评分排序、搜索与原图": "Adult illustration gallery with score sorting, search and originals", "最新上传": "Latest uploads", "官网排序": "Site order", "最高评分": "Highest score"},
    es: {"成人插画图库，支持评分排序、搜索与原图": "Galería de ilustraciones para adultos con puntuación, búsqueda y originales", "最新上传": "Últimas subidas", "官网排序": "Orden del sitio", "最高评分": "Mayor puntuación"},
    ru: {"成人插画图库，支持评分排序、搜索与原图": "Галерея иллюстраций для взрослых с рейтингом, поиском и оригиналами", "最新上传": "Новые загрузки", "官网排序": "Порядок сайта", "最高评分": "По рейтингу"},
    ar: {"成人插画图库，支持评分排序、搜索与原图": "معرض رسوم للبالغين مع الترتيب والبحث والصور الأصلية", "最新上传": "أحدث الرفع", "官网排序": "ترتيب الموقع", "最高评分": "الأعلى تقييمًا"},
  },
  key: 'yandere', name: 'yande.re', version: '0.0.15', minAppVersion: '0.10.5', type: 'comic', category: 'illustration', language: 'en', color: '#6b7ea8',
  homepage: 'https://yande.re/', description: '成人插画图库，支持评分排序、搜索与原图', domains: ['yande.re'], network: {mode: 'native', vpnHint: true},
  imageHeaders: {Referer: 'https://yande.re/'},
  idPattern: '^\\d{1,12}$', defaultFeed: 'popular', feeds: [{key: 'popular', label: '最新上传', commonFilters: {score: {range: true}}, options: [
    {key: 'rating', label: '站点分级', default: '', values: [{value: '', label: '全部'}, {value: 'safe', label: 'Safe'}, {value: 'questionable', label: 'Questionable'}, {value: 'explicit', label: 'Explicit'}]},
    {key: 'sort', label: '排序', default: 'latest', values: yandereSorts},
  ]}],
  searchCommonFilters: {score: {range: true}},
  searchFilters: [
    {key: 'rating', label: '站点分级', default: '', values: [{value: '', label: '全部'}, {value: 'safe', label: 'Safe'}, {value: 'questionable', label: 'Questionable'}, {value: 'explicit', label: 'Explicit'}]},
    {key: 'sort', label: '排序', default: '', values: [{value: '', label: '默认'}, ...yandereSorts]},
  ],
  async searchSuggestions(keyword) {
    const match = /^(.*\s)?(-?)([^\s:]+)$/.exec(String(keyword || ''));
    if (!match) return [];
    const rows = await this.http.json('https://yande.re/tag.json', {params: {name: match[3] + '*', order: 'count', limit: 10}});
    if (!Array.isArray(rows)) throw Park.error('PARSE', '媒体数据无效');
    return rows.filter(row => typeof row.name === 'string').slice(0, 10).map(row => ({
      keyword: (match[1] || '') + match[2] + row.name, label: row.name.replace(/_/g, ' '), subtitle: '',
    }));
  },
  validId(v) { const id = String(v || ''); if (!/^\d{1,12}$/.test(id)) throw Park.error('NOT_FOUND', '图片编号无效'); return id; },
  async api(params) { const r = await this.http.get('https://yande.re/post.json', {params, headers: {Referer: 'https://yande.re/'}}); if (!r.ok) throw Park.error('HTTP', 'yande.re 请求失败', {status: r.status}); try { const d = r.json(); if (!Array.isArray(d)) throw 0; return d; } catch (_) { throw Park.error('PARSE', 'yande.re 返回的数据无效'); } },
  item(p) {
    const id = this.validId(p?.id), cover = String(p?.preview_url || p?.sample_url || '');
    if (!cover || !(p.file_url || p.jpeg_url)) return null;
    const tags = String(p.tags || '').split(/\s+/).filter(Boolean);
    // Exclude the tagging request from display only, keeping the original search keywords.
    const title = tags.filter(tag => !/^tagme$/i.test(tag)).slice(0, 8).join(' ');
    const time = new Date(Number(p.created_at) * 1000);
    return {
      id, title: title || 'yande.re #' + id, cover,
      coverAspect: Number(p.preview_width) && Number(p.preview_height) ? Number(p.preview_width) / Number(p.preview_height) : 1,
      url: 'https://yande.re/post/show/' + id, pages: 1,
      uploaded: p.created_at && Number.isFinite(time.getTime()) ? time.toISOString() : undefined,
      description: 'rating:' + String(p.rating || 'unknown') + (Number.isFinite(Number(p.score)) ? '\nscore:' + p.score : ''),
      tags: tags.map(name => ({name, keyword: name})),
    };
  },
  // /post uses index time and visibility rules that /post.json does not.
  // Keep the site's page size and presentation order, including delayed posts.
  async indexPage(page, tags) {
    const params = {};
    if (page > 1) params.page = page;
    if (tags) params.tags = tags;
    const response = await this.http.get('https://yande.re/post', {params, headers: this.imageHeaders});
    if (!response.ok) throw Park.error('HTTP', 'yande.re 请求失败', {status: response.status});
    const invalid = () => Park.error('PARSE', 'yande.re 返回的数据无效');
    const html = response.body;
    if (!html || html.length > 4 * 1024 * 1024) throw invalid();
    const doc = Park.html.parse(html);
    const list = doc.querySelector('#post-list-posts');
    if (!list) {
      if (/\bNobody here\b/i.test(doc.querySelector('#post-list')?.textContent || '')) {
        return {items: [], page, hasNext: false};
      }
      throw invalid();
    }
    // Read embedded JSON as data only. Never execute page scripts.
    const posts = new Map();
    for (const line of html.split('\n')) {
      const match = /^\s*Post\.register\((\{.*\})\);?\s*$/.exec(line);
      if (!match) continue;
      let row;
      try { row = JSON.parse(match[1]); } catch (_) { throw invalid(); }
      posts.set(this.validId(row?.id), row);
    }
    const items = [];
    for (const node of list.querySelectorAll('li[id^="p"]')) {
      const id = node.getAttribute('id').slice(1);
      const row = posts.get(id);
      if (!row) throw invalid();
      const item = this.item(row);
      if (item) items.push(item);
    }
    if (!items.length) throw invalid();
    return {items, page, hasNext: !!doc.querySelector('a[rel="next"], link[rel="next"]')};
  },
  async listing(req = {}, feed = false) {
    const options = feed ? req.options : req.filters;
    const rating = String(options?.rating ?? '');
    const sort = String(options?.sort ?? '') || (feed ? 'latest' : '');
    if (!['', 'safe', 'questionable', 'explicit'].includes(rating) || (sort && !yandereSorts.some(o => o.value === sort))) throw Park.error('CONFIG', '筛选参数无效');
    const text = String(feed ? '' : req.keyword || '').trim();
    let words = text.split(/\s+/).filter(Boolean);
    const wordCount = words.length;
    if (rating) words = words.filter(w => !/^-?rating:/i.test(w));
    if (sort) words = words.filter(w => !/^-?order:/i.test(w));
    if (rating) words.push('rating:' + rating);
    if (sort === 'latest') words.push('order:id_desc');
    if (sort === 'score') words.push('order:score');
    const score = req.common?.score;
    if (score && (score.min !== undefined || score.max !== undefined)) {
      words = words.filter(word => !/^-?score:/i.test(word));
      words.push('score:' + (score.min ?? '') + '..' + (score.max ?? ''));
    }
    const page = Math.max(1, Math.floor(Number(req.page) || 1));
    if (sort === 'date') return this.indexPage(page, words.join(' '));
    const load = tags => this.api({limit: 20, tags, page});
    // Only join a plain phrase when the original query returned no posts.
    const phrase = /^[a-z0-9][a-z0-9-]*(?:\s+[a-z0-9][a-z0-9-]*)+$/i.test(text) &&
      !/\b(?:or|and|not)\b/i.test(text) ? text.replace(/\s+/g, '_') : '';
    let joined = !!phrase && page > 1 && req.cursor === 'joined:' + page;
    const alternate = () => [phrase, ...words.slice(wordCount)].join(' ');
    let rows = await load(joined ? alternate() : words.join(' '));
    if (phrase && page === 1 && !rows.length) {
      rows = await load(alternate());
      joined = true;
    }
    return {items: rows.map(x => this.item(x)).filter(Boolean), page, hasNext: rows.length >= 20,
      ...(joined && rows.length >= 20 ? {cursor: 'joined:' + (page + 1)} : {})};
  },
  async feed(key, req) { if (key !== 'popular') throw Park.error('CONFIG', '未知热门列表'); return this.listing(req, true); },
  async search(req) { return this.listing(req); },
  async post(value) {
    const id = String(Number(this.validId(value)));
    const rows = await this.api({tags: 'id:' + id, limit: 1});
    const post = rows.find(row => String(row?.id) === id);
    if (!post) throw Park.error('NOT_FOUND', '图片不存在');
    return post;
  },
  async detail(value) {
    const item = this.item(await this.post(value));
    if (!item) throw Park.error('NOT_FOUND', '图片不存在');
    return {...item, chapters: [{id: '_', title: '原图', count: 1}]};
  },
  async comments(value, req = {}) {
    const id = this.validId(value);
    if (req.parentId || Number(req.page) > 1) return {items: [], hasNext: false};
    const rows = await this.http.json('https://yande.re/comment.json', {params: {post_id: id}});
    if (!Array.isArray(rows) || rows.some(c => !c.id || String(c.post_id) !== id || typeof c.body !== 'string')) throw Park.error('PARSE', '评论数据无效');
    return {items: rows.map(c => ({id: String(c.id), author: {name: String(c.creator || ''),
      url: c.creator_id ? 'https://yande.re/user/show/' + c.creator_id : undefined},
      body: Park.comments.text(c.body), date: typeof c.created_at === 'number' ? new Date(c.created_at * 1000).toISOString() : c.created_at,
    })).filter(c => c.body.length), hasNext: false};
  },
  async chapter(value) {
    const post = await this.post(value);
    const url = post.file_url || post.jpeg_url;
    if (!url) throw Park.error('NOT_FOUND', '图片不存在');
    return {pages: [{url, width: Number(post.width) || undefined, height: Number(post.height) || undefined}]};
  },
});
