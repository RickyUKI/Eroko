import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {probeScript} from '../tools/publish_sources.mjs';
import {loadSource} from '../tools/source-runner/host.mjs';

const fixture = (body, status = 200) => ({
  status, ok: status === 200, body: JSON.stringify(body), json: () => body
});

test('E-Hentai distinguishes empty search, malformed page, and missing metadata', async () => {
  const {def} = await loadSource('ehentai.js');
  const origin = 'https://e-hentai.org';
  const list = '<a href="/g/42/0123456789/">Demo</a>';
  const read = (html, data) => ({...def, wait: async () => {},
    http: {post: async () => fixture(data)}}).readListing(html, origin);
  assert.deepEqual((await read('<p>No hits found</p>')).metas, []);
  assert.deepEqual((await read('<p>Found 0 results</p>')).metas, []);
  await assert.rejects(read('<h1>Temporary site error</h1>'), {code: 'PARSE'});
  for (const error of [{error: 'busy'}, {gmetadata: []}, {gmetadata: [{error: 'missing'}]}, {gmetadata: [{gid: 43, token: '0123456789'}]}, {gmetadata: 'oops'}]) {
    await assert.rejects(read(list, error), {code: 'PARSE'});
  }
  const row = {gid: 42, token: '0123456789', title: 'Demo'};
  assert.deepEqual((await read(list, {gmetadata: [row]})).metas, [row]);
});

test('E-Hentai resolves legacy IDs and preserves the chosen origin only with a matching session', async () => {
  const {def} = await loadSource('ehentai.js');
  const ex = 'https://exhentai.org', pub = 'https://e-hentai.org';
  const accounts = new Map();
  const source = {...def, config: {site: 'exhentai'}, cookies: {get: async origin => accounts.get(origin) || {}}};
  const id = '42/0123456789';
  assert.deepEqual(await source.splitId(id), [42, '0123456789', pub]);
  assert.equal(await source.siteBase(ex), pub);
  const session = {ipb_member_id: 'test-1', ipb_pass_hash: 'demo'};
  accounts.set(ex, {...session, igneous: 'demo'});
  accounts.set(pub, session);
  assert.deepEqual(await source.splitId(pub + '/g/' + id + '/'), [42, '0123456789', pub]);
  assert.deepEqual(await source.splitId(ex + '/g/' + id + '/'), [42, '0123456789', ex]);
  accounts.set(pub, {...session, ipb_member_id: 'test-2'});
  assert.equal(await source.siteBase(ex), pub);
});

test('WNACG resolves extra pages by actual IDs when the slide response stops at three links', async () => {
  const {def} = await loadSource('wnacg.js');
  const pages = new Map([
    ['/photos-item-aid-42.html', 'mReader.initData({"page_url":["/1.jpg","/2.jpg","/3.jpg"],"page_size":[[40,60],[50,70],[60,80],[70,90]]})'],
    ['/photos-index-aid-42.html', '<a href="/photos-slide-aid-42.html"></a><div class="pic_box"><a href="/photos-view-id-901.html"></a></div>'],
    ['/photos-view-id-901.html', '<a href="/photos-index-aid-42.html"></a><select class="pageselect">' +
      [901, 904, 912, 932].map(id => '<option value="' + id + '"></option>').join('') + '</select>'],
    ['/photos-view-id-932.html', '<a href="/photos-index-aid-42.html"></a><input name="pid" value="932"><img id="picarea" src="/4.jpg">']
  ]);
  const source = {...def, pageCache: new Map(), pageRequests: new Map(), request: async (path, parse) => {
    assert(pages.has(path), path);
    const html = pages.get(path);
    pages.delete(path);
    return parse(html, 'https://www.wnacg.com');
  }};
  const chapter = await source.chapter('42');
  assert.equal(chapter.pages.length, 4);
  assert.equal((await source.resolveImage({id: '42', token: '1'})).url, 'https://www.wnacg.com/2.jpg');
  assert.equal(pages.size, 3);
  assert.equal((await source.resolveImage({id: '42', token: '3'})).url, 'https://www.wnacg.com/4.jpg');
  assert.equal(pages.size, 0);
  await assert.rejects(source.resolveImage({id: '42', token: '4'}), {code: 'NOT_FOUND'});
});

test('yande.re only joins plain empty queries and reuses that spelling and score filter on later pages', async () => {
  const {def} = await loadSource('yandere.js');
  const calls = [];
  const source = {...def, item: v => v, api: async ({tags, page}) => {
    calls.push([tags, page]);
    return tags.startsWith('demo_art') ? Array(20).fill({id: '10'}) : [];
  }};
  const query = {keyword: 'demo art', filters: {rating: 'safe', sort: 'score'}, common: {score: {min: 4}}};
  const first = await source.search(query);
  assert.equal(first.hasNext, true);
  await source.search({...query, page: 2, cursor: first.cursor});
  await source.search({keyword: 'demo -art'});
  assert.deepEqual(calls, [
    ['demo art rating:safe order:score score:4..', 1],
    ['demo_art rating:safe order:score score:4..', 1],
    ['demo_art rating:safe order:score score:4..', 2],
    ['demo -art', 1]
  ]);
});

test('Iwara keeps public document reads header-free and authenticated requests on the API', async () => {
  const {def} = await loadSource('iwara.js');
  const requests = [];
  const source = {...def, store: new Map(), getAccessToken: async () => 'example',
    http: {get: async (url, options) => {requests.push([url, options]); return fixture({});}}};
  await source.api('/video/12345678');
  assert.equal(requests[0][1].headers, undefined);
  source.store.set('refreshToken', 'example');
  await source.api('/video/12345678');
  assert.equal(requests[1][0], 'https://api.iwara.tv/video/12345678');
  assert.equal(requests[1][1].mode, 'native');
  assert.equal(requests[1][1].followRedirects, false);
  assert.equal(requests[1][1].headers.Authorization, 'Bearer example');
});

test('publishing accepts directory selectors only for declared single- or multi-choice filters', () => {
  const runtime = readFileSync(new URL('../assets/runtime/park_runtime.js', import.meta.url), 'utf8');
  const probe = (directory, type) => {
    const feed = {key: 'browse', label: 'Browse', options: [{key: 'tag', label: 'Tag', type}], directory};
    const fixture = {key: 'demo', name: 'Demo', version: '0.0.1', feeds: [feed]};
    probeScript(runtime, 'Park.register(' + JSON.stringify(fixture) + ')', 'demo.js');
  };
  for (const mode of ['page', 'shortcut']) {
    const directory = {option: 'tag', mode};
    for (const type of ['multi', 'select', undefined]) probe(directory, type);
    assert.throws(() => probe(directory, 'text'), /目录/);
    assert.throws(() => probe({...directory, option: 'other'}), /目录/);
    assert.throws(() => probe({...directory, extra: 'invalid'}), /目录/);
  }
  assert.throws(() => probe({option: 'tag', mode: 'auto'}), /目录/);
  assert.throws(() => probe(null), /目录/);
});
