import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

// A warm plugin instance must serve page two from the same snapshot, but a
// manual refresh of page one must read and replace that snapshot immediately.
function mock(handler) {
  const urls = [];
  Park.__native.request = async request => {
    const url = new URL(request.url);
    assert.equal(url.searchParams.has('refresh'), false);
    urls.push(url.pathname);
    const {body, status = 200} = handler(url);
    return {url: request.url, status, headers: {}, body: typeof body === 'string' ? body : JSON.stringify(body)};
  };
  return urls;
}

async function check(read, urls) {
  const first = await read({page: 1});
  assert.equal(first.items[0].title, 'Demo 1');
  assert.equal(first.hasNext, true);
  const calls = urls.length;
  assert.equal((await read({page: 2, cursor: first.cursor})).items[0].title, 'Demo 1');
  assert.equal(urls.length, calls);
  const fresh = await read({page: 1, refresh: true});
  assert.equal(fresh.items[0].title, 'Demo 2');
  const refreshedCalls = urls.length;
  assert.ok(refreshedCalls > calls);
  assert.equal((await read({page: 2, cursor: fresh.cursor})).items[0].title, 'Demo 2');
  assert.equal((await read({page: 2, cursor: fresh.cursor, refresh: true})).items[0].title, 'Demo 2');
  assert.equal(urls.length, refreshedCalls);
}

for (const [site, category] of [['nudecosplay', 1790], ['cosplaytele', 194]]) {
  test(site + ' popular refresh reads the ranking and gallery metadata again', async () => {
    let version = 0;
    const urls = mock(url => {
      if (url.pathname.endsWith('/posts')) {
        return {body: url.searchParams.get('slug').split(',').map(slug => ({
          id: Number(slug), slug, categories: [category], title: {rendered: 'Demo ' + version},
          content: {rendered: '<img src="' + url.origin + '/wp-content/uploads/demo.jpg">'},
        }))};
      }
      version++;
      const links = Array.from({length: 21}, (_, i) => '<a href="' + url.origin + '/' + (i + 1) + '/">Demo</a>').join('');
      return {body: site === 'nudecosplay'
        ? '<div class="jeg_main_content"><article><div class="jeg_post_title">' + links + '</div></article></div>'
        : '<div><h3>Popular Cosplay</h3></div><div><div class="post-title">' + links + '</div></div>'};
    });
    const {call} = await loadSource(site + '.js');
    await check(req => call('feed', 'popular', req), urls);
  });
}

for (const method of ['feed', 'search']) {
  test('GalgameX filtered ' + method + ' replaces the entire paging snapshot', async () => {
    let version = 0;
    const urls = mock(() => {
      version++;
      const items = Array.from({length: 49}, (_, i) => ({
        id: String(i + 1), title: 'Demo ' + version, resourcePlatforms: ['windows'],
      }));
      return {body: {code: '00000', data: {offset: 0, limit: 100, total: items.length, items}}};
    });
    const {call} = await loadSource('galgamex.js');
    const filters = {platform: 'windows'};
    await check(req => method === 'search' ? call('search', {...req, keyword: 'demo', filters})
      : call('feed', 'latest', {...req, options: filters}), urls);
  });

  test('Hanime ' + method + ' updates the shared catalog', async () => {
    let version = 0;
    const urls = mock(() => {
      version++;
      return {body: Array.from({length: 25}, (_, i) => ({slug: 'demo-' + i, name: 'Demo ' + version}))};
    });
    const {call} = await loadSource('hanime.js');
    await check(req => method === 'search' ? call('search', {...req, keyword: 'demo'})
      : call('feed', 'rank', req), urls);
  });

  test('Studio ' + method + ' updates all touched chunks without refetching chunk zero twice', async () => {
    let version = 0;
    const urls = mock(url => {
      const offset = Number(/_(\d+)\.json$/.exec(url.pathname)[1]);
      if (offset === 0) version++;
      const Rows = Array.from({length: 12}, (_, i) => ({
        MovieID: '120120_' + (10 + offset + i), Title: 'Demo ' + version,
      }));
      return {body: {Rows, TotalRows: 36, SplitSize: 12}};
    });
    const {call} = await loadSource('catalog-studios.js');
    await check(req => method === 'search' ? call('search', {...req, keyword: 'demo'})
      : call('feed', '1pondo', req), urls);
    assert.equal(urls.length, 6);
  });
}

test('Gamcore refresh updates the fallback title index', async () => {
  let version = 0;
  const urls = mock(url => {
    if (url.pathname === '/search') return {status: 403, body: ''};
    version++;
    const titles = Array.from({length: 31}, (_, i) => ['demo_' + i, 'Demo ' + version]);
    return {body: 'var t = ' + JSON.stringify(titles)};
  });
  const {call} = await loadSource('gamcore.js');
  await check(req => call('search', {...req, keyword: 'demo'}), urls);
});

test('Studio metadata search passes refresh to each catalog without evicting another sort', async () => {
  let version = 1;
  const urls = mock(url => {
    if (url.hostname === 'www.caribbeancom.com') {
      const html = '<html><body><div class="grid is-movie"><div class="entry"><div class="meta-title">' +
        '<a href="/moviepages/120120-001/index.html">Demo</a></div></div></div></body></html>';
      return {body: Buffer.from(html).toString('base64')};
    }
    return {body: {TotalRows: 1, SplitSize: 1, Rows: [{MovieID: '120120_01', Title: 'Demo ' + version}]}};
  });
  const {call} = await loadSource('catalog-studios.js');
  const oldest = () => call('feed', '1pondo', {page: 1, options: {sort: 'oldest'}});
  await oldest();
  await call('metadataSearch', 'demo');
  version++;
  const fresh = await call('metadataSearch', 'demo', {refresh: true});
  assert.deepEqual(fresh.slice(0, 3).map(item => item.title), ['Demo 2', 'Demo 2', 'Demo 2']);
  assert.equal((await oldest()).items[0].title, 'Demo 1');
  assert.equal(urls.length, 9);
});
