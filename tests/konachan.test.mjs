import test from 'node:test';
import assert from 'node:assert/strict';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const {manifest, call} = await loadSource('konachan.js');
const origin = 'https://konachan.com';
const post = id => ({
  id, tags: 'night_sky landscape', rating: 's', score: 0, created_at: 1700000000,
  preview_url: '/data/preview/' + id + '.jpg', preview_width: 180, preview_height: 120,
  file_url: '//konachan.com/image/' + id + '/night sky.png', width: 2400, height: 1600,
});
const posts = Array.from({length: 20}, (_, i) => post(100 - i));

// Exercise the shared transport and manifest without loading any external images or scripts.
function respond(t, handler) {
  const previous = Park.__native.request;
  t.after(() => { Park.__native.request = previous; });
  const requests = [];
  Park.__native.request = async req => {
    const url = new URL(req.url);
    assert.deepEqual(req.headers ?? {}, {}, 'metadata should be eligible for a plain verified GET');
    requests.push({origin: url.origin, path: url.pathname, params: Object.fromEntries(url.searchParams), mode: req.mode});
    const body = handler(url);
    return {status: 200, headers: {}, url: req.url, body: typeof body === 'string' ? body : JSON.stringify(body)};
  };
  return requests;
}

test('Konachan defaults both discovery and browsing to latest uploads and paginates by server response', async t => {
  const feed = manifest.feeds.find(row => row.key === manifest.defaultFeed);
  const options = Object.fromEntries(feed.options.map(o => [o.key, o.default]));
  assert.deepEqual(options, {rating: '', sort: 'latest'});
  assert.equal(feed.label, '最新上传');
  assert.deepEqual(feed.options.find(o => o.key === 'sort').values.map(v => v.label), ['最新上传', '官网排序', '最高评分']);
  assert.deepEqual(manifest.domains, ['konachan.com']);
  assert.deepEqual(manifest.imageNetwork, {origin, mode: 'browser', domains: ['konachan.com']});
  assert.equal(manifest.imageHeaders.Referer, origin + '/');
  const requests = respond(t, url => url.searchParams.get('page') === '2' ? [post(80)] : posts);
  for (const req of [{}, {options}, {options: {sort: ''}}]) {
    const first = await call('feed', feed.key, req);
    assert.deepEqual(first.items.map(row => row.id), posts.map(row => String(row.id)));
    assert.equal(first.hasNext, true);
  }
  const second = await call('feed', feed.key, {options, page: 2});
  assert.equal(second.hasNext, false);
  assert.equal(second.items[0].id, '80');
  assert.ok(requests.every(req => req.mode === 'browser' && req.origin === origin && req.path === '/post.json' &&
    req.params.limit === '20' && req.params.tags === 'order:id_desc'));
});

test('Konachan gives posts awaiting tags distinct titles without losing the searchable tag', async t => {
  const rows = [
    {...post(6101), tags: 'tagme'},
    {...post(6102), tags: '  TAGME  tagme '},
    {...post(6103), tags: 'night_sky tagme landscape'},
  ];
  const requests = respond(t, () => rows);
  const expected = ['Konachan.com #6101', 'Konachan.com #6102', 'night_sky landscape'];
  const latest = await call('feed', 'latest', {});
  assert.deepEqual(latest.items.map(item => item.title), expected);
  assert.deepEqual(latest.items[0].tags, [{name: 'tagme', keyword: 'tagme'}]);
  for (const item of latest.items) {
    const detail = await call('detail', item.id);
    assert.equal(detail.title, item.title);
    assert.deepEqual(detail.tags, item.tags);
  }
  assert.equal(requests.length, 1);
  const search = await call('search', {keyword: 'tagme'});
  assert.equal(requests.at(-1).params.tags, 'tagme');
  assert.deepEqual(search.items.map(item => item.title), expected);
  assert.deepEqual((await call('feed', 'daily', {})).items.map(item => item.title), expected);
});

test('Konachan skips only whole tagme tokens before taking eight title tags on direct detail reads', async t => {
  const row = {...post(6104), tags: 'tagme night_sky landscape tagme_artist blue moon stars clouds water trees'};
  respond(t, () => [row]);
  assert.equal((await call('detail', '6104')).title, 'night_sky landscape tagme_artist blue moon stars clouds water');
  for (const tags of ['tagme', '', undefined]) {
    row.tags = tags;
    assert.equal((await call('detail', '6104')).title, 'Konachan.com #6104');
  }
});

test('Konachan lists the three current charts once each, in server order, with reusable details', async t => {
  assert.deepEqual(manifest.feeds.map(feed => feed.label), ['最新上传', '日榜', '周榜', '月榜']);
  const rows = Array.from({length: 40}, (_, i) => post(5000 + (i * 7) % 40));
  const requests = respond(t, url => {
    assert.equal(url.href, origin + url.pathname, 'the chart handoff requires a query-free URL');
    return rows;
  });
  for (const [feed, period] of [['daily', 'day'], ['weekly', 'week'], ['monthly', 'month']]) {
    const page = await call('feed', feed, {page: 1});
    assert.deepEqual(page.items.map(item => item.id), rows.map(row => String(row.id)));
    assert.equal(page.hasNext, false);
    assert.equal((await call('detail', '5000')).id, '5000');
    assert.match((await call('chapter', '5000', '_')).pages[0].url, /image\/5000\//);
    const next = await call('feed', feed, {page: 2});
    assert.deepEqual(next.items, []);
    assert.equal(next.hasNext, false);
    assert.deepEqual(requests.at(-1), {origin, path: '/post/popular_by_' + period + '.json', params: {}, mode: 'browser'});
  }
  await assert.rejects(call('feed', 'unknown', {}), {code: 'CONFIG'});
  assert.equal(requests.length, 3);
});

test('Konachan handles empty charts without silently substituting latest posts', async t => {
  const requests = respond(t, url => url.pathname.endsWith('day.json') ? [] : {invalid: true});
  const empty = await call('feed', 'daily', {});
  assert.deepEqual(empty.items, []);
  assert.equal(empty.hasNext, false);
  await assert.rejects(call('feed', 'weekly', {}), {code: 'PARSE'});
  assert.equal(requests.length, 2);
});

test('Konachan keeps usable covers and page boundaries when a list has incomplete or hidden posts', async t => {
  const rows = posts.map(row => ({...row}));
  delete rows[0].preview_url;
  rows[0].jpeg_url = '/jpeg/100.jpg';
  delete rows[1].preview_url;
  rows[2].private = true;
  delete rows[3].rating;
  rows[4] = {id: 96, status: 'deleted'};
  rows[5] = {id: 95, tags: 'sky', rating: 's'};
  const requests = respond(t, () => rows);
  const first = await call('feed', manifest.defaultFeed, {});
  assert.equal(first.items.length, 16);
  assert.equal(first.items[0].cover, origin + '/jpeg/100.jpg');
  assert.equal(first.items[1].cover, origin + '/image/99/night%20sky.png');
  assert.equal(first.items[2].id, '94');
  assert.equal(first.hasNext, true);
  assert.equal(requests.length, 1);
  rows.splice(0, rows.length, {id: 95, tags: 'sky', rating: 's'});
  await assert.rejects(call('feed', manifest.defaultFeed, {}), {code: 'PARSE'});
});

test('Konachan reuses complete list metadata for detail and chapter, revalidating incomplete rows', async t => {
  const row = post(987654);
  const requests = respond(t, url => url.searchParams.get('tags') === 'id:987654' ? [post(987654)] : [row]);
  await call('feed', manifest.defaultFeed, {});
  assert.equal((await call('detail', '987654')).id, '987654');
  assert.equal((await call('chapter', '987654', '_')).pages[0].width, 2400);
  assert.equal(requests.length, 1);
  delete row.file_url;
  await call('feed', manifest.defaultFeed, {});
  await call('chapter', '987654', '_');
  assert.equal(requests.length, 3);
  assert.equal(requests[2].params.tags, 'id:987654');
});

test('Konachan keeps at most two pages of metadata for one minute and always refreshes the feed', async t => {
  let now = Date.now();
  t.mock.method(Date, 'now', () => now);
  const requests = respond(t, url => {
    const id = url.searchParams.get('tags').match(/^id:(\d+)$/)?.[1];
    if (id) return [post(Number(id))];
    const page = Number(url.searchParams.get('page'));
    return Array.from({length: 20}, (_, i) => post(1000 * page + i));
  });
  for (const page of [1, 2, 3]) await call('feed', 'latest', {page});
  await call('detail', '3000');
  await call('detail', '2000');
  assert.equal(requests.length, 3);
  await call('detail', '1000');
  assert.equal(requests[3].params.tags, 'id:1000');
  now += 60001;
  await call('detail', '3000');
  assert.equal(requests[4].params.tags, 'id:3000');
  await call('feed', 'latest', {page: 1});
  assert.equal(requests[5].params.tags, 'order:id_desc');
});

test('Konachan preserves official list order without executing scripts, and distinguishes no results from invalid HTML', async t => {
  const html = '<ul id="post-list-posts"><li id="p7"></li><li id="p9"></li></ul>' +
    '<script>\n' + [9, 7, 10].map(id => 'Post.register(' + JSON.stringify(post(id)) + ');').join('\n') +
    '\nthrow new Error("not data");\n</script><a rel="next">Next</a>';
  const responses = [html, '<div id="post-list">Nobody here but us chickens!</div>', '<p>Unavailable</p>',
    html.replace('id="p7"', 'id="p14"')];
  const requests = respond(t, () => responses.shift());
  const req = {options: {sort: 'date', rating: 'safe'}, common: {score: {min: 0, max: 20}}};
  const first = await call('feed', manifest.defaultFeed, req);
  assert.deepEqual(first.items.map(row => row.id), ['7', '9']);
  assert.equal(first.hasNext, true);
  const second = await call('feed', manifest.defaultFeed, {...req, page: 2});
  assert.deepEqual(second.items, []);
  assert.equal(second.hasNext, false);
  assert.equal(requests[0].path, '/post');
  assert.deepEqual(requests[1].params, {page: '2', tags: 'rating:safe score:0..20'});
  for (let i = 0; i < 2; ++i) await assert.rejects(call('feed', manifest.defaultFeed, req), {code: 'PARSE'});
});

test('Konachan supports tag suggestions, preserves the query on paging, and replaces only explicitly chosen filters', async t => {
  const requests = respond(t, url => url.pathname === '/tag.json' ? [{name: 'night_sky'}] :
    url.searchParams.get('tags').startsWith('night_sky') ? posts : []);
  const results = await call('searchSuggestions', 'landscape -night');
  assert.equal(results[0].keyword, 'landscape -night_sky');
  assert.equal(requests[0].params.name_pattern, 'night');
  const req = {keyword: 'night sky', filters: {sort: 'score', rating: 'safe'}, common: {score: {min: -5}}};
  const first = await call('search', req);
  await call('search', {...req, page: 2, cursor: first.cursor});
  await call('search', {keyword: 'forest order:id rating:safe score:10..', filters: {sort: 'latest'}, common: {score: {max: 7}}});
  assert.deepEqual(requests.slice(1).map(r => r.params.tags), [
    'night sky rating:safe order:score score:-5..', 'night_sky rating:safe order:score score:-5..',
    'night_sky rating:safe order:score score:-5..', 'forest rating:safe order:id_desc score:..7',
  ]);
  await assert.rejects(call('search', {keyword: 'forest', filters: {sort: 'bad'}}), {code: 'CONFIG'});
});

test('Konachan validates IDs and media, loads original resolution, and falls back to JPEG when needed', async t => {
  const row = post(42);
  const requests = respond(t, () => [row]);
  await assert.rejects(call('detail', '../42'), {code: 'NOT_FOUND'});
  assert.equal(requests.length, 0);
  const detail = await call('detail', '42');
  assert.equal(detail.cover, origin + '/data/preview/42.jpg');
  assert.equal(detail.coverAspect, 1.5);
  assert.equal(detail.url, origin + '/post/show/42');
  assert.equal(detail.chapters.length, 1);
  assert.equal(detail.tags[0].keyword, 'night_sky');
  assert.deepEqual((await call('chapter', '42', '_')).pages, [
    {url: origin + '/image/42/night%20sky.png', width: 2400, height: 1600},
  ]);
  row.preview_url = 'data:image/gif,ignored';
  row.sample_url = '//cdn.konachan.com/sample.jpg';
  row.file_url = 'https://login@konachan.com/photo';
  row.jpeg_url = '/jpeg/42.jpg';
  row.jpeg_width = 1200;
  assert.equal((await call('detail', '42')).cover, 'https://cdn.konachan.com/sample.jpg');
  assert.equal((await call('chapter', '42', '_')).pages[0].width, 1200);
  for (const unsafe of ['https://127.0.0.1/private', 'https://konachan.com.example.org/file.jpg',
    '//notkonachan.com/preview', 'https://konachan.com:8000/private', 'http://konachan.com/image.jpg', '/']) {
    row.sample_url = row.jpeg_url = unsafe;
    assert.equal((await call('detail', '42')).cover, '');
    await assert.rejects(call('chapter', '42', '_'), {code: 'PARSE'});
  }
  row.id = 44;
  await assert.rejects(call('detail', '42'), {code: 'NOT_FOUND'});
  assert.ok(requests.every(req => req.mode === 'browser' && req.params.tags === 'id:42' && req.params.limit === '1'));
});

test('Konachan keeps the original and safe alternate images on direct and cached reads', async t => {
  const row = {...post(987655), width: 6400, height: 4024, file_size: 21378474,
    jpeg_url: '/jpeg/987655/night sky.jpg', sample_url: '//cdn.konachan.com/sample/987655.jpg'};
  const requests = respond(t, () => [row]);
  const expected = [{url: origin + '/image/987655/night%20sky.png', width: 6400, height: 4024,
    fallbacks: [origin + '/jpeg/987655/night%20sky.jpg', 'https://cdn.konachan.com/sample/987655.jpg']}];
  assert.deepEqual((await call('chapter', '987655', '_')).pages, expected);
  await call('feed', 'latest', {page: 1});
  assert.deepEqual((await call('chapter', '987655', '_')).pages, expected);
  assert.equal(requests.length, 2);
});

test('Konachan never uses duplicate, off-site or preview URLs as alternate pages', async t => {
  const row = {...post(987656), jpeg_url: '/jpeg/987656.jpg', sample_url: origin + '/jpeg/987656.jpg'};
  respond(t, () => [row]);
  const page = async () => (await call('chapter', '987656', '_')).pages[0];
  assert.deepEqual((await page()).fallbacks, [origin + '/jpeg/987656.jpg']);
  row.sample_url = 'https://konachan.com.example.org/other.jpg';
  row.jpeg_url = row.file_url;
  assert.equal((await page()).fallbacks, undefined);
  delete row.file_url;
  row.jpeg_url = '/jpeg/987656.jpg';
  row.sample_url = '/sample/987656.jpg';
  assert.deepEqual((await page()).fallbacks, [origin + '/sample/987656.jpg']);
  delete row.jpeg_url;
  delete row.sample_url;
  await assert.rejects(call('chapter', '987656', '_'), {code: 'PARSE'});
});

test('Konachan reads comments for the requested post only', async t => {
  const comment = {id: 3, post_id: 42, creator: 'Guest', creator_id: 1, body: 'Demo'};
  const requests = respond(t, () => [comment]);
  const comments = await call('comments', '42', {page: 1});
  assert.deepEqual(requests[0].params, {post_id: '42', page: '1'});
  assert.equal(comments.items[0].author.url, origin + '/user/show/1');
  comment.post_id = 43;
  await assert.rejects(call('comments', '42', {}), {code: 'PARSE'});
});

test('Konachan returns a confirmation prompt on a challenge instead of reporting an empty feed', async t => {
  const previous = Park.__native.request;
  t.after(() => { Park.__native.request = previous; });
  const requests = [];
  Park.__native.request = async req => {
    assert.deepEqual(req.headers ?? {}, {});
    requests.push([new URL(req.url).origin, req.mode]);
    return {status: requests.length === 1 ? 403 : 200, url: req.url, headers: {'cf-mitigated': 'challenge'}, body: ''};
  };
  await assert.rejects(call('feed', manifest.defaultFeed, {}), {code: 'CONFIRM_REQUIRED'});
  assert.deepEqual(requests, [[origin, 'browser']]);
  await assert.rejects(call('feed', manifest.defaultFeed, {}), {code: 'CONFIRM_REQUIRED'});
  assert.deepEqual(requests, [[origin, 'browser'], [origin, 'browser']]);
});
