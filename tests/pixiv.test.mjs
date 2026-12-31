import test from 'node:test';
import assert from 'node:assert/strict';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const {manifest, call, def} = await loadSource('pixiv.js');
const art = (id, illustType = 0) => ({id, illustType, title: 'Art', url: 'https://i.pximg.net/cover.png'});
const novel = id => ({id, title: 'Story', userName: 'Author', language: 'ja', description: 'Intro', tags: ['tag']});
const ids = page => page.items.map(item => item.id);
function mock(t, handler, signedIn = false) {
  t.mock.method(def.cookies, 'get', async () => signedIn ? {PHPSESSID: '1_test'} : {});
  t.mock.method(Park.__native, 'request', async req => {
    const {pathname, searchParams} = new URL(req.url);
    const body = pathname === '/ajax/user/extra' ? {following: 1} : handler(pathname, Object.fromEntries(searchParams));
    assert.notEqual(body, undefined, pathname);
    return {status: 200, url: req.url, headers: {}, body: JSON.stringify(pathname === '/ranking.php' ? body : {error: false, body})};
  });
}

test('Pixiv has distinct tabs, a mixed homepage and collision-free IDs', async t => {
  assert.equal(manifest.defaultFeed, 'recommended');
  assert.deepEqual(manifest.feeds.map(f => f.label), [
    '首页', '推荐插画', '推荐漫画', '推荐小说', '最新插画·漫画', '最新小说', '排行榜',
  ]);
  assert.deepEqual(manifest.feeds.filter(f => f.album === false).map(f => f.key), ['recommendedNovel', 'newNovels']);
  assert.equal(manifest.capabilities.textChapter, true);
  assert.equal(manifest.capabilities.chapter, true);
  mock(t, path => ({
    '/ajax/illust/discovery': {illusts: [art(1), art(2, 1), art(3, 2), art(1), {...art(4), isMasked: true}]},
    '/ajax/novel/discovery': {novels: [novel(1), {...novel(2), isAdContainer: true}, {...novel(3), isMasked: true}]},
    '/ajax/top/manga': {thumbnails: {illust: [art(2, 1), art(5, 1)]}, page: {recommend: {ids: [5, 2]}}},
    '/ranking.php': {contents: [art(2, 1)], date: '20261110', next: false},
  })[path]);
  const first = await call('feed', 'recommended', {options: {content: '@setting'}});
  assert.deepEqual(ids(first), ['1', 'novel:1', '5', '2']);
  const next = await call('feed', 'recommended', {page: 2, cursor: first.cursor});
  assert.equal(next.hasNext, false);
  assert.equal(next.items.length, 0);
  assert.deepEqual(ids(await call('feed', 'recommendedIllust', {})), ['1']);
  assert.deepEqual(ids(await call('feed', 'recommendedManga', {})), ['5', '2']);
  assert.deepEqual(ids(await call('feed', 'recommendedNovel', {})), ['novel:1']);
  assert.deepEqual(ids(await call('feed', 'ranking', {})), ['2']);
  await assert.rejects(call('feed', 'recommendedNovel', {page: 2, cursor: '["invalid"]'}), {code: 'CONFIG'});
});

test('Pixiv latest feeds ask for login and never silently substitute other content', async t => {
  mock(t, () => assert.fail('anonymous latest must not request any works'));
  for (const key of ['newIllustrations', 'newNovels']) {
    await assert.rejects(call('feed', key, {}), {code: 'LOGIN_REQUIRED'});
    await assert.rejects(call('feed', key, {options: {audience: 'following'}}), {code: 'LOGIN_REQUIRED'});
  }
});

test('Pixiv newest art uses a shared boundary without skipping manga between requests', async t => {
  mock(t, (path, params) => {
    assert.equal(params.r18, 'false');
    if (path === '/ajax/novel/new') return {novels: [novel(4), novel(3)]};
    assert.equal(path, '/ajax/illust/new');
    const batch = params.type === 'illust' ? [10, 9, 7, 4] : [8, 6, 5, 3];
    const rows = batch.filter(n => !Number(params.lastId) || n < Number(params.lastId)).slice(0, 2);
    return {illusts: rows.map(n => art(n, params.type === 'illust' ? 0 : 1))};
  }, true);
  const all = [];
  let cursor;
  for (let page = 1; page <= 6; page++) {
    const result = await call('feed', 'newIllustrations', {page, cursor});
    all.push(...ids(result));
    cursor = result.cursor;
    if (!result.hasNext) break;
  }
  assert.deepEqual(all, ['10', '9', '8', '7', '6', '5', '4', '3']);
  const novels = await call('feed', 'newNovels', {});
  assert.deepEqual(ids(novels), ['novel:4', 'novel:3']);
  const repeated = await call('feed', 'newNovels', {page: 2, cursor: novels.cursor});
  assert.equal(repeated.hasNext, false);
  assert.deepEqual(repeated.items, []);
});

test('Pixiv follows respect page order and exclude unrelated thumbnails', async t => {
  mock(t, (path, params) => {
    assert.equal(params.p, '2');
    assert.equal(params.mode, 'all');
    const page = {ids: ['3', '2'], hasNext: false};
    if (path === '/ajax/follow_latest/illust') return {page, thumbnails: {illust: [art(1),art(2),art(3,1)]}};
    if (path === '/ajax/follow_latest/novel') return {page, thumbnails: {novel: [novel(1),novel(2),novel(3)]}};
  }, true);
  const req = {page: 2, options: {audience: 'following'}};
  assert.deepEqual(ids(await call('feed', 'newIllustrations', req)), ['3', '2']);
  assert.deepEqual(ids(await call('feed', 'newNovels', req)), ['novel:3', 'novel:2']);
});

test('Pixiv novel tags, text, permissions and chapter IDs stay separate from illustrations', async t => {
  mock(t, path => {
    if (path === '/ajax/search/novels/test') return {novel: {data: [novel(1)], lastPage: 1, total: 1}};
    if (path === '/ajax/novel/1') return {...novel(1), tags: {tags: [{tag: 'test'}]},
      content: '[chapter:Start]\nStory[newpage]Ending\n[[rb:Word > Reading]]\n[uploadedimage:1]'};
    if (path === '/ajax/novel/2') return {...novel(2), content: 'Preview', isMasked: true};
    if (path === '/ajax/novel/3') return {...novel(3), content: '', isLoginOnly: true};
  });
  const result = await call('search', {keyword: 'test', filters: {content: 'novel'}});
  assert.deepEqual(ids(result), ['novel:1']);
  const detail = await call('detail', result.items[0].id);
  assert.equal(detail.mediaKind, 'novel');
  assert.equal(detail.url, 'https://www.pixiv.net/novel/show.php?id=1');
  assert.equal(detail.cover, '');
  assert.equal(detail.tags[0].tags[0].filters.content, 'novel');
  for (const key of ['relatedAvailable', 'commentsAvailable', 'interactionAvailable']) assert.equal(detail[key], false);
  const chapter = await call('textChapter', detail.id, '_');
  assert.deepEqual(chapter.paragraphs, ['Start', 'Story', 'Ending', 'Word（Reading）']);
  await assert.rejects(call('textChapter', 'novel:1', 'novel:2'), {code: 'NOT_FOUND'});
  await assert.rejects(call('textChapter', 'novel:2', '_'), {code: 'LOGIN_REQUIRED'});
  await assert.rejects(call('detail', 'novel:3'), {code: 'LOGIN_REQUIRED'});
  await assert.rejects(call('detail', 'novel:1/../2'), {code: 'NOT_FOUND'});
});

test('Pixiv homepage reuses ranked thumbnails, accepts old cursors and keeps novels out of albums', async t => {
  const paths = [];
  mock(t, path => {
    paths.push(path);
    if (path === '/ajax/illust/discovery') return {illusts: [art(1)]};
    if (path === '/ajax/novel/discovery') return {novels: [novel(1)]};
    if (path === '/ajax/top/manga') return {
      thumbnails: {illust: [art(2, 1), art(3, 1), art(4, 1), art(5, 1)]},
      page: {recommend: {ids: [2, 3, 4]}, ranking: {items: [{id: 5}, {id: 2}]}},
    };
    const match = /^\/ajax\/illust\/(\d+)(\/pages)?$/.exec(path);
    if (match) {
      const urls = {original: 'https://i.pximg.net/original.png'};
      return match[2] ? [{urls}] : {...art(match[1]), urls, pageCount: 1};
    }
  });
  const first = await call('feed', 'recommended', {});
  assert.deepEqual(ids(first), ['1', 'novel:1', '2', '3', '5', '4']);
  assert.equal(paths.length, 3);
  const old = await call('feed', 'recommended', {page: 2, cursor: JSON.stringify({seen: ['1'], rankPage: 1})});
  assert.deepEqual(ids(old), ['novel:1']);
  const album = await call('subscription.media', {feed: 'recommended'}, {page: 1});
  assert.deepEqual(ids(album), ['1', '2', '3', '5', '4']);
  assert.ok(album.items.every(it => it.media[0].type === 'image'));
});

test('Pixiv albums keep ordered accessible works and request pages only for multiple images', async t => {
  const url = id => 'https://i.pximg.net/' + id + '.jpg';
  t.mock.method(def, 'feed', async () => ({items: ['1','2','3','4','5'].map(id => ({id})),
    cursor: 'next', hasNext: true}));
  const pages = [];
  t.mock.method(def, 'request', async path => {
    if (path.endsWith('/pages')) {
      pages.push(path);
      return [1, 2].map(i => ({urls: {original: url('p' + i)}}));
    }
    const id = path.split('/').at(-1);
    if (id === '2') throw Park.error('NOT_FOUND', '删除');
    return {id, illustType: 0, isMasked: id === '4', pageCount: id === '3' ? 2 : 1,
      urls: {original: id === '5' ? 'https://other.example.org/test.jpg' : url(id)}};
  });
  const result = await call('subscription.media', {feed: 'recommended'}, {page: 1});
  assert.deepEqual(ids(result), ['1', '3']);
  assert.deepEqual(pages, ['/ajax/illust/3/pages']);
  assert.deepEqual(result.items.flatMap(item => item.media.map(m => m.url)), [url('1'), url('p1'), url('p2')]);
  assert.equal(JSON.parse(result.cursor).token, 'next');
});

test('Pixiv albums preserve cancellation, rate limiting and all-failed login errors', async t => {
  t.mock.method(def, 'feed', async () => ({items: [{id: '1'}, {id: '2'}]}));
  let code;
  t.mock.method(def, 'artwork', async id => {
    if (code !== 'LOGIN_REQUIRED' && id === '1') return {pageCount: 1, urls: {original: 'https://i.pximg.net/1.png'}};
    throw Park.error(code, code, {status: 429});
  });
  for (code of ['CANCELLED', 'HTTP', 'LOGIN_REQUIRED', 'NETWORK', 'CONFIRM_REQUIRED']) {
    await assert.rejects(call('subscription.media', {feed: 'recommended'}, {page: 1}), {code});
  }
});
