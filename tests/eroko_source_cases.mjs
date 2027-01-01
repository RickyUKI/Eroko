import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource} from '../tools/source-runner/host.mjs';

// All media URLs and identifiers are synthetic. No network requests are sent.
const fansly = (await loadSource('fansly.js')).def;
const fc2 = (await loadSource('catalog-fc2.js')).def;
const fanbox = (await loadSource('fanbox.js')).def;
const {def: myfans, manifest: myfansManifest} = await loadSource('myfans.js');

function errorCode(code) {
  return error => error?.code === code;
}

function ensureOk(response) {
  if (!response.ok) throw Object.assign(new Error('HTTP'), {code: 'HTTP'});
  return response;
}

function loginFixture(account, failure) {
  const values = Object.fromEntries(account.requiredCookies.map(key => [key, 'demo']));
  const initial = {...values, context: 'demo'};
  let jar = {...initial};
  const events = [];
  const source = {
    store: new Map(),
    cookies: {
      async get(url) {
        assert.equal(url, account.cookieUrl);
        return {...jar};
      },
      async set(url, entries) {
        assert.equal(url, account.cookieUrl);
        events.push('set');
        Object.assign(jar, entries);
      },
      async clear(url) {
        assert.equal(url, account.cookieUrl);
        events.push('clear');
        jar = {};
      }
    },
    http: {
      async get() {
        events.push('check');
        if (failure === 'NETWORK') throw Object.assign(new Error('Offline'), {code: failure});
        return {ok: false, status: 401};
      }
    }
  };
  return {source, initial, values, events};
}

for (const [key, name] of [['x', 'X'], ['reddit', 'Reddit']]) {
  const {manifest, def: {account}} = await loadSource(key + '.js');
  test(key + ' keeps its source key and displays the brand name in every language', () => {
    assert.equal(manifest.key, key);
    assert.equal(manifest.name, name);
    for (const translations of Object.values(manifest.i18n)) {
      assert.equal(translations[manifest.name] ?? manifest.name, name);
    }
  });

  test(key + ' checks the existing web session and retains it on failure until explicit logout', async () => {
    for (const failure of ['NETWORK', 'LOGIN_REQUIRED']) {
      const {source, initial, values, events} = loginFixture(account, failure);
      await assert.rejects(account.login.call(source, values), errorCode(failure));
      assert.deepEqual(events, ['check']);
      assert.deepEqual(await source.cookies.get(account.cookieUrl), initial);
      await account.logout.call(source);
      assert.deepEqual(events, ['check', 'clear']);
      assert.deepEqual(await source.cookies.get(account.cookieUrl), {});
    }
  });

  test(key + ' still validates and clears rejected manual credentials when any required value differs', async () => {
    for (const field of account.requiredCookies) {
      for (const failure of ['NETWORK', 'LOGIN_REQUIRED']) {
        const {source, values, events} = loginFixture(account, failure);
        values[field] = 'changed';
        await assert.rejects(account.login.call(source, values), errorCode(failure));
        assert.deepEqual(events, ['set', 'check', 'clear']);
        assert.deepEqual(await source.cookies.get(account.cookieUrl), {});
      }
    }
  });
}

// Model the first-party responses after the web login, including a new
// CSRF cookie on every /home read. All requests terminate in this fixture.
async function xWebFixture({early, viewer, homeStatus=200, body, switchUser=false, viewerStatus=200}={}) {
  const {account, subscription, updateSubscriptions} = (await loadSource('x.js')).def;
  const {source, values, events} = loginFixture(account);
  Object.assign(source, {subscription, updateSubscriptions});
  const shell = [
    'https://abs.twimg.com/x-web/entry-client-logged-out-demo.js',
    'https://abs.twimg.com/x-web/entry-client-demo.js', 'A'.repeat(72),
    '/graphql/early_demo/earlyActiveUserRequestQuery',
    'id:"full_demo",metadata:{},name:"viewerQuery",operationKind:"query"',
    '{"screen_name":"not_the_viewer"}'
  ].join(' ');
  const requests = [];
  let version = 0;
  source.http.get = async (url, options) => {
    if (url === 'https://x.com/home') {
      requests.push('home');
      const update = {ct0: 'rotation-' + ++version};
      if (switchUser) update.auth_token = 'another-account';
      await source.cookies.set(account.cookieUrl, update);
      return {status: homeStatus, ok: homeStatus === 200, body: body ?? shell};
    }
    const full = url.endsWith('/viewerQuery');
    assert.equal(url, 'https://api.x.com/graphql/' +
      (full ? 'full_demo/viewerQuery' : 'early_demo/earlyActiveUserRequestQuery'));
    requests.push(full ? 'full' : 'early');
    const cookies = await source.cookies.get(account.cookieUrl);
    assert.equal(options.headers['X-CSRF-Token'], cookies.ct0);
    return {status: viewerStatus, ok: viewerStatus === 200, json: () => ({data: full ? viewer : early})};
  };
  return {account, subscription, source, requests, events, login: () => account.login.call(source, values)};
}

async function xTargetsFixture({early, viewer, lazyReposts = false}={}) {
  const body = [
    'https://abs.twimg.com/x-web/entry-client-demo.js', 'A'.repeat(72),
    '/graphql/early_demo/earlyActiveUserRequestQuery',
    'id:"full_demo",metadata:{},name:"viewerQuery",operationKind:"query"',
    ...['followingQuery', 'UserByScreenName', 'communitiesMembershipsQuery', 'UserOriginalsTimeline',
      ...(lazyReposts ? [] : ['UserRepostsTimeline'])].map(name =>
      'id:"' + name + '_demo",metadata:{},name:"' + name + '",operationKind:"query"')
  ].join(' ');
  const fixture = await xWebFixture({body, viewer, early: early ?? {activeUser: {rest_id: '1', screen_name: 'viewer'}}});
  const {source, subscription} = fixture;
  await fixture.login();
  const get = source.http.get, operations = [], replies = [];
  source.http.get = async (url, options) => {
    if (url === 'https://x.com/home' || url.endsWith('/earlyActiveUserRequestQuery') || url.endsWith('/viewerQuery'))
      return get(url, options);
    const name = url.split('/').at(-1);
    assert.equal(url, 'https://api.x.com/graphql/' + name + '_demo/' + name);
    operations.push({name, variables: JSON.parse(options.params.variables)});
    assert.ok(replies.length, 'unexpected request for ' + name);
    const data = replies.shift();
    if (data instanceof Error) throw data;
    return {ok: true, status: 200, json: () => ({data})};
  };
  source.http.post = () => assert.fail('subscribing must not change the account on X');
  const targets = options => subscription.targets.call(source, {mode: 'page', ...options});
  return {...fixture, operations, replies, targets};
}

function followingReply(entries, cursor) {
  const rows = [...entries];
  if (cursor) rows.push({content: {cursorType: 'Bottom', value: cursor}});
  return {user: {result: {
    __typename: 'User', rest_id: '1', screen_name: 'viewer',
    timeline_v2: {timeline: {instructions: [{type: 'TimelineAddEntries', entries: rows}]}}
  }}};
}

test('X searches Following pages by handle and display name, retaining cursors across empty matches', async () => {
  const {targets, replies, operations} = await xTargetsFixture();
  const user = {__typename: 'User', rest_id: '2', core: {name: '示例昵称', screen_name: 'Artist_1'}};
  const entry = {entryId: 'user-2', content: {content: {user_result: {result: user}}}};
  const other = {__typename: 'User', rest_id: '3', legacy: {screen_name: 'Other'}, mentions: [user]};
  const legacy = {content: {itemContent: {user_results: {result: other}}}};
  const reply = followingReply([
    legacy, {...entry, entryId: 'who-to-follow-2'},
    {content: {itemContent: {user_results: {result: {...user, relationship_perspectives: {following: false}}}}}}
  ], 'next');
  replies.push(reply, followingReply([entry, entry], 'next'), followingReply([entry]), reply);
  const first = await targets({query: '@ARTIST_1'});
  assert.deepEqual(first, {targets: [], queryApplied: false, hasNext: true, cursor: 'next'});
  const second = await targets({query: '@ARTIST_1', cursor: first.cursor});
  const expected = [{id: 'artist_1', label: '示例昵称 · @artist_1', kind: 'creator'}];
  assert.deepEqual(second.targets, expected);
  assert.equal(second.hasNext, false);
  assert.equal(second.cursor, null);
  assert.deepEqual((await targets({query: '昵称'})).targets, expected);
  assert.deepEqual((await targets()).targets, [{id: 'other', label: '@other', kind: 'creator'}]);
  assert.deepEqual(operations, [null, 'next', null, null].map(cursor => ({
    name: 'followingQuery', variables: {screenName: 'viewer', count: 100, cursor}
  })));
});

test('X uses the matching full viewer identity for Following and keeps communities separate', async () => {
  const early = {activeUser: {rest_id: '1'}};
  const viewer = {viewer: {user: {result: {rest_id: '1', screen_name: 'member'}}}};
  const {targets, replies, operations, source} = await xTargetsFixture({early, viewer});
  replies.push(followingReply([]), {items: [{__typename: 'Community', rest_id: '23', name: 'Club'}]}, {unexpected: 1});
  assert.equal((await targets()).targets.length, 0);
  assert.equal(operations[0].variables.screenName, 'member');
  const community = await targets({kind: 'community', query: 'Club'});
  assert.equal(community.targets[0].id, 'community:23');
  assert.equal(operations[1].name, 'communitiesMembershipsQuery');
  await assert.rejects(targets(), errorCode('PARSE'));
  source.store.delete('account');
  await assert.rejects(targets(), errorCode('LOGIN_REQUIRED'));
  assert.equal(operations.length, 3);
});

test('X manual subscriptions normalize a handle or profile and never follow the account remotely', async () => {
  const {source, subscription, replies, operations} = await xTargetsFixture();
  const resolve = input => subscription.resolve.call(source, input);
  const {call} = await loadSource('x.js');
  for (const input of ['@Artist_1', ' ＠ARTIST_1 ', 'https://x.com/Artist_1/media', 'https://twitter.com/artist_1']) {
    assert.deepEqual(await call('updateSubscriptions.normalize', 'posts', input), {id: 'artist_1', label: '@artist_1'});
  }
  for (const input of ['https://x.com.example/artist_1', 'https://x.com:9090/artist_1', 'https://[', 'https://x.com/home']) {
    assert.throws(() => subscription.normalize(input), errorCode('CONFIG'));
  }
  replies.push({user_result_by_screen_name: {result: {rest_id: '42', core: {name: 'Artist', screen_name: 'Artist_1'}}}});
  assert.equal((await resolve('@Artist_1')).label, 'Artist · @artist_1');
  source.store.delete('account');
  assert.equal((await resolve('@Other')).id, 'other');
  assert.deepEqual(operations, [{name: 'UserByScreenName', variables: {screenName: 'artist_1', withIdentity: false}}]);
});

const xProfile = {user: {result: {rest_id: '42', core: {screen_name: 'demo'}}}};
function xPost(id, day, author = '42', extra = {}) {
  const screen_name = author === '42' ? 'demo' : 'artist';
  return {__typename: 'Tweet', rest_id: id, core: {user_results: {result: {rest_id: author, core: {screen_name}}}},
    legacy: {full_text: 'post ' + id, created_at: new Date(Date.UTC(2026, 0, day)).toISOString(), ...extra}};
}
function xTimeline(tweets, cursor, end = false) {
  const entries = tweets.map(result => ({entryId: 'tweet-' + result.rest_id,
    content: {itemContent: {tweet_results: {result}}}}));
  if (cursor) entries.push({entryId: 'cursor-bottom', content: {cursorType: 'Bottom', value: cursor}});
  const instructions = [{type: 'TimelineAddEntries', entries}];
  if (end) instructions.push({type: 'TimelineTerminateTimeline', direction: 'Bottom'});
  return {user: {result: {timeline: {timeline: {instructions}}}}};
}

test('X merges originals and reposts by share time, keeping quotes, original authors, IDs and media', async () => {
  const {source, subscription, replies, operations} = await xTargetsFixture();
  const original = xPost('12', 1, '7', {extended_entities: {media: [
    {type: 'photo', id_str: '55', media_url_https: 'https://pbs.twimg.com/p.jpg'},
    {type: 'video', id_str: '56', media_url_https: 'https://pbs.twimg.com/v.jpg',
      video_info: {variants: [{content_type: 'video/mp4', url: 'https://video.twimg.com/v.mp4'}]}}
  ]}});
  const repost = xPost('95', 9, '42', {retweeted_status_result: {result: {tweet: original}}});
  const quote = {...xPost('76', 7), quoted_status_result: {result: original}};
  const single = xTimeline([quote, xPost('87', 8), xPost('64', 6, '7')], 'own');
  const shared = xTimeline([repost, xPost('94', 4, '42', {retweeted_status_result: {result: original}}),
    xPost('93', 3, '42', {retweeted_status_result: {result: {__typename: 'TweetTombstone'}}}),
    xPost('92', 2, '42', {retweeted_status_result: {}}), xPost('91', 1),
    xPost('90', 1, '7', {retweeted_status_result: {result: xPost('88', 1)}})], 'shared');
  replies.push(xProfile, single, shared);
  const page = await subscription.posts.call(source, 'https://x.com/demo/reposts', {});
  assert.deepEqual(Array.from(page.items, p => p.id), ['12', '87', '76']);
  const [first, , last] = page.items;
  assert.equal(first.repostedBy, 'demo');
  assert.equal(first.uploader, 'artist');
  assert.equal(first.text, 'post 12');
  assert.equal(first.date, repost.legacy.created_at);
  assert.equal(first.url, 'https://x.com/i/status/12');
  assert.equal(first.media[1].url, 'https://video.twimg.com/v.mp4');
  assert.equal(last.text, 'post 76');
  assert.equal(last.repostedBy, undefined);
  assert.equal(page.hasNext, true);
  assert.deepEqual(operations[2], {name: 'UserRepostsTimeline', variables: {screenName: 'demo', count: 20, cursor: null}});

  replies.push(xProfile, xTimeline([], 'own'), xTimeline([], 'more'));
  const next = await subscription.posts.call(source, 'demo', {cursor: page.cursor});
  assert.deepEqual(operations.slice(-2).map(o => o.variables.cursor), ['own', 'shared']);
  assert.equal(next.hasNext, true);
  replies.push(xProfile, xTimeline([repost], 'ignored', true));
  const tail = await subscription.posts.call(source, 'demo', {cursor: next.cursor});
  assert.equal(operations.at(-1).variables.cursor, 'more');
  assert.equal(operations.filter(o => o.name === 'UserOriginalsTimeline').length, 2);
  assert.equal(tail.items[0].id, '12');
  assert.equal(tail.hasNext, false);

  replies.push(xProfile, single, shared);
  const updates = await source.updateSubscriptions.check.call(source, {dimension: 'posts', target: 'demo'});
  assert.equal(updates.items[0].id, '12');
  assert.equal(updates.items[0].title, '↻ @demo · @artist');
  replies.push(xProfile, single, shared);
  const album = await subscription.media.call(source, {target: 'demo', options: {mediaType: 'image'}});
  assert.equal(album.items.length, 1);
  assert.equal(album.items[0].media.length, 1);
  assert.equal(album.items[0].media[0].id, '55');
});

test('X preserves originals on repost errors, propagates cancellation and avoids restarting exhausted streams', async () => {
  const {source, subscription, replies, operations} = await xTargetsFixture();
  const posts = cursor => subscription.posts.call(source, 'demo', {cursor});
  const own = xTimeline([xPost('87', 8)], 'own');
  replies.push(xProfile, own, new Error('network'));
  const first = await posts();
  assert.equal(first.items[0].id, '87');
  assert.equal(first.repostsUnavailable, true);
  replies.push(xProfile, xTimeline([]));
  assert.equal((await posts(first.cursor)).hasNext, false);
  assert.equal(operations.at(-1).name, 'UserOriginalsTimeline');
  for (const code of ['LOGIN_REQUIRED', 'CANCELLED']) {
    replies.push(xProfile, own, Object.assign(new Error(code), {code}));
    await assert.rejects(posts(), errorCode(code));
  }
  replies.push(xProfile, xTimeline([]), xTimeline([], 'only'));
  const pending = await posts();
  replies.push(xProfile, new Error('retry'));
  await assert.rejects(posts(pending.cursor), /retry/);
  replies.push(xProfile);
  await assert.rejects(posts('xr1:[{},null]'), errorCode('PARSE'));
});

test('X discovers the separate repost operation from the profile route and handles a repost-only account', async () => {
  const {source, subscription, replies} = await xTargetsFixture({lazyReposts: true});
  const requests = [];
  source.http.text = async url => {
    requests.push(url);
    if (url.endsWith('/entry-client-demo.js'))
      return 'r("/search");function load(){import("./shares.js")}r("/$username/_profile/reposts")';
    assert.equal(url, 'https://abs.twimg.com/x-web/shares.js');
    return 'id:"UserRepostsTimeline_demo",metadata:{},name:"UserRepostsTimeline",operationKind:"query"';
  };
  const post = xPost('123', 3, '42', {retweeted_status_result: {result: xPost('111', 1, '7')}});
  replies.push(xProfile, xTimeline([]), xTimeline([post]));
  const page = await subscription.posts.call(source, 'demo', {});
  assert.deepEqual(Array.from(page.items, p => p.id), ['111']);
  assert.equal(requests.length, 2);
  assert.equal(page.hasNext, false);
});

test('X signed-out profiles stay on the anonymous media path without sending login data', async () => {
  const {def: {account, subscription}} = await loadSource('x.js');
  const {source} = loginFixture(account);
  await source.cookies.clear(account.cookieUrl);
  const calls = [];
  source.http.get = async (url, options) => {
    calls.push(url);
    assert.equal(options.headers.Cookie, '');
    assert.equal(options.headers.Authorization, '');
    return {ok: true, json: () => ({code: 200, results: []})};
  };
  const page = await subscription.posts.call(source, 'demo', {});
  assert.deepEqual(calls, ['https://api.fxtwitter.com/2/profile/demo/media']);
  assert.equal(page.hasNext, false);
});

test('X legacy mixed timelines accept plural reposts and keep sensitive status without a second request', async () => {
  const {def: {account, subscription}} = await loadSource('x.js');
  const {source} = loginFixture(account);
  const calls = [];
  source.http.text = async () => ['"' + 'A'.repeat(72) + '"',
    ...['UserTweets', 'UserByScreenName'].map(name => 'queryId:"demo",operationName:"' + name + '",featureSwitches:[]')].join(' ');
  source.http.get = async url => {
    if (url === 'https://x.com/home') return {ok: true, status: 200, body:
      '<script src="https://abs.twimg.com/main.demo.js"></script><script>window.__INITIAL_STATE__={}</script>'};
    calls.push(url.split('/').at(-1));
    const rt = xPost('33', 3, '42', {possibly_sensitive: true, retweeted_status_results: {result: xPost('11', 1, '7')}});
    return {ok: true, status: 200, json: () => ({data: calls.length === 1 ? xProfile : xTimeline([rt, xPost('22', 2)], 'legacy')})};
  };
  const page = await subscription.posts.call(source, 'demo', {});
  assert.deepEqual(calls, ['UserByScreenName', 'UserTweets']);
  assert.equal(page.cursor, 'legacy');
  assert.deepEqual(Array.from(page.items, p => p.id), ['11', '22']);
  assert.equal(page.items[0].sensitive, true);
});

test('X web login and subsequent account check use the current session and the signed-in user', async () => {
  const user = {rest_id: '1482', core: {screen_name: 'fixture_user'}};
  for (const early of [
    {activeUser: user}, {active_user: user}, {viewer: {user_results: {result: user}}},
    {viewer_v2: {user_result: {result: user}}}, {viewer: {user: {result: user}}},
    {viewer: {userResult: {result: {id_str: '1482', screen_name: 'fixture_user'}}}}
  ]) {
    const {login, account, source, requests} = await xWebFixture({early});
    assert.equal((await login()).name, 'fixture_user');
    const status = await account.status.call(source);
    assert.equal(status.loggedIn, true);
    assert.equal(status.name, 'fixture_user');
    assert.deepEqual(requests, ['home', 'early', 'home', 'early']);
  }
});

test('X incomplete viewer metadata triggers one full viewer check, never a suggested profile', async () => {
  const early = {viewer: {suggestions: [{__typename: 'User', rest_id: '1'}]}};
  const viewer = {viewer: {user: {rest_id: '2', screen_name: 'self'}}};
  const good = await xWebFixture({early, viewer});
  assert.equal((await good.login()).name, 'self');
  assert.deepEqual(good.requests, ['home', 'early', 'full']);
  const bad = await xWebFixture({early, viewer: early});
  await assert.rejects(bad.login(), errorCode('PARSE'));
  assert.deepEqual(bad.requests, ['home', 'early', 'full']);
  assert.equal(bad.source.store.get('account'), null);
});

test('X rejects changed or denied sessions and distinguishes website errors from sign-out', async () => {
  for (const [options, code] of [
    [{switchUser:true}, 'LOGIN_REQUIRED'],
    [{body:'https://abs.twimg.com/x-web/entry-client-logged-out-demo.js'}, 'LOGIN_REQUIRED'],
    [{early:{viewer:{is_logged_in:false}}}, 'LOGIN_REQUIRED'],
    [{viewerStatus:401}, 'LOGIN_REQUIRED'],
    [{homeStatus:403}, 'BLOCKED'], [{homeStatus:429}, 'BLOCKED'],
    [{homeStatus:503}, 'HTTP'], [{body:'<html>changed shell</html>'}, 'PARSE']
  ]) {
    const {login, requests, events, source} = await xWebFixture(options);
    await assert.rejects(login(), errorCode(code));
    assert.deepEqual(requests, options.viewerStatus || options.early ? ['home', 'early'] : ['home']);
    assert.equal(source.store.get('account'), null);
    assert.ok(!events.includes('clear'));
  }
});

test('Fansly never creates a playable URL from an empty media location', async () => {
  for (const value of [null, '', '   ', undefined, 'https://cdn3.fansly.com/']) {
    assert.equal(fansly.cleanUrl(value), '');
  }
  const id = '10000000000000000';
  const source = {...fansly, store: {get() { return false; }}};
  function fixture(media, access = true) {
    return source.work({mediaOfferId: id}, {accountMedia: [{id, access,
      media: {type: 2, mimetype: 'video/mp4', ...media}}]}).entry;
  }
  assert.equal(fixture({}).access, false);
  const location = 'https://cdn3.fansly.com/demo.mp4';
  assert.equal(fixture({location}).media.location, location);
  assert.equal(fixture({location, flags: 128}).access, false);
  assert.equal(fixture({location}, false).access, false);
  const blocked = {...source, loadMedia: async () => fixture({location, flags: 128})};
  await assert.rejects(blocked.videos(id), errorCode('LOGIN_REQUIRED'));
  const paid = {...source, loadMedia: async () => fixture({location}, false)};
  await assert.rejects(paid.videos(id), errorCode('UNSUPPORTED'));
});

test('Fansly does not reuse a legacy CDN root cached as playable', async () => {
  const id = '10000000000000000';
  const old = {[id]: {access: true, fetchedAt: Date.now(), media: {location: 'https://cdn3.fansly.com/'}}};
  let fetched = false;
  const source = {...fansly, store: {get: key => key === 'media' ? old : null, set() {}},
    async api() { fetched = true; return []; }};
  await assert.rejects(source.loadMedia(id), errorCode('NOT_FOUND'));
  assert.equal(fetched, true);
});

test('FC2 detects the login route and does not infer it for other blocked pages', async () => {
  const source = {...fc2, http: {ensureOk, async get(url) { return {url, ok: false, status: 403}; }}};
  for (const link of ['https://adult.contents.fc2.com/lk/services/id/login?route=demo',
                      'https://fc2.com/login.php']) {
    await assert.rejects(source.contentPage(link), errorCode('LOGIN_REQUIRED'));
  }
  await assert.rejects(source.contentPage('https://adult.contents.fc2.com/search/'), errorCode('HTTP'));
});

function fanboxFixture(status, body) {
  return {...fanbox, http: {ensureOk, async get(url) {
    assert.equal(new URL(url).origin, 'https://api.fanbox.cc');
    return {status, ok: status === 200, json: () => ({body: body(url)})};
  }}};
}

test('FANBOX separates login, denial, client error and service error', async () => {
  for (const [status, code] of [[400,'HTTP'], [401,'LOGIN_REQUIRED'], [403,'BLOCKED'], [503,'HTTP']]) {
    await assert.rejects(fanbox.subscription.posts.call(fanboxFixture(status), 'demo', {}), errorCode(code));
  }
});

test('FANBOX rejects malformed and cross-creator pages and preserves preview locks', async () => {
  for (const invalid of [{}, {pageUrls:['https://example.com/']},
    {pageUrls:['https://api.fanbox.cc/post.listCreator?creatorId=other']}]) {
    await assert.rejects(fanbox.subscription.posts.call(fanboxFixture(200, () => invalid), 'demo', {}), errorCode('PARSE'));
  }
  const source = fanboxFixture(200, url => url.includes('paginateCreator')
    ? {pageUrls:['https://api.fanbox.cc/post.listCreator?creatorId=demo']}
    : {posts:[{id:'1', isRestricted:true, cover:{url:'https://example.com/fixture.jpg'}}]});
  const result = await fanbox.subscription.posts.call(source, 'demo', {});
  assert.equal(result.hasNext, false);
  assert.equal(result.items[0].locked, true);
  assert.equal(result.items[0].media[0].previewOnly, true);
});

const postID = '00000000-0000-4000-8000-000000000001';
const artwork = 'https://cdn.example.invalid/preview.jpg';
const trial = 'https://cdn.example.invalid/trial.m3u8?revision=1';
const full = 'https://cdn.example.invalid/main.mp4';
const sample = {
  id: postID, visible: false, kind: 'video', user: {name: 'Demo'},
  body: 'Example', published_at: '2026-01-01T00:00:00Z',
  videos: {trial: [{url: trial, image_url: artwork}]},
  images: [{url: 'https://cdn.example.invalid/private.jpg'}]
};

function myfansFixture(resolve, status = 200) {
  return {...myfans, http: {async get(url, options) {
    assert.equal(options.params.sexual_orientation, 'woman');
    assert.equal(new URL(url).origin, 'https://api.myfans.jp');
    assert.equal(Object.keys(options.headers).some(key => key.toLowerCase() === 'cookie'), false);
    return {status, ok: status === 200, json: () => resolve(new URL(url).pathname, options.params)};
  }}};
}

test('MyFans opens the daily overall ranking and continues on the matching second page', async () => {
  assert.equal(myfansManifest.defaultFeed, 'ranking');
  assert.deepEqual(myfansManifest.feeds.map(f => f.key), ['ranking', 'recommend']);
  assert.deepEqual(Object.fromEntries(myfansManifest.feeds[0].options.map(o => [o.key, o.default])),
    {category: 'all', term: 'daily'});
  const rows = Array.from({length: 11}, (_, i) => ({
    ...sample, id: postID.slice(0, -2) + String(i + 1).padStart(2, '0')
  }));
  const source = myfansFixture((path, params) => {
    assert.equal(params.term, 'daily');
    if (path === '/api/ranking/posts') {
      assert.equal(params.all_posts_limit, 10);
      return [{genre: {key: 'f-demo'}, data: [rows[10]]}, {genre: {key: 'all'}, data: rows.slice(0, 10)}];
    }
    assert.equal(path, '/api/ranking/posts/all');
    assert.equal(params.page, 2);
    return {data: [rows[10]], pagination: {next: null}};
  });
  const first = await source.feed(myfansManifest.defaultFeed);
  assert.equal(first.cursor, '2');
  const second = await source.feed(myfansManifest.defaultFeed, {cursor: first.cursor});
  assert.deepEqual([...first.items, ...second.items].map(p => p.id), rows.map(p => p.id));
  assert.equal(second.hasNext, false);
});

test('MyFans keeps the full selection available and respects the end of the feed', async () => {
  const rows = Array.from({length: 6}, (_, i) => ({...sample, id: postID.slice(0, -1) + (i + 1)}));
  const source = myfansFixture((path, params) => {
    assert.equal(path, '/api/stream/posts/pick');
    assert.equal(params.per_page, 10);
    return {data: rows, pagination: {next: null}};
  });
  const page = await source.feed('recommend');
  assert.deepEqual(page.items.map(p => p.id), rows.map(p => p.id));
  assert.equal(page.hasNext, false);
});

test('MyFans resolves posts by UUID without needing a feed, and renews the public trial on playback', async () => {
  assert.equal(myfansManifest.capabilities.detail, true);
  assert.equal(myfansManifest.capabilities.videos, true);
  assert.equal(myfansManifest.type, 'comic');
  let row = sample;
  const source = myfansFixture(path => {
    assert.equal(path, '/api/v2/posts/' + postID);
    return row;
  });
  const detail = await source.detail(postID);
  assert.equal(detail.id, postID);
  assert.equal(detail.url, 'https://myfans.jp/posts/' + postID);
  assert.equal(detail.title, 'Demo');
  assert.equal(detail.date, sample.published_at);
  assert.equal(detail.cover, artwork);
  assert.equal(detail.presentation, 'post');
  assert.equal(detail.text, sample.body);
  assert.equal(detail.description, undefined);
  assert.equal(detail.subtitle, undefined);
  assert.equal(detail.locked, false);
  assert.equal(detail.media.length, 1);
  assert.equal(detail.media[0].previewOnly, true);
  assert.deepEqual(detail.blocks.map(b => b.type), ['text', 'video']);
  assert.equal(detail.blocks[1].id, detail.media[0].id);
  assert.equal(detail.blocks[1].url, undefined);
  assert.ok(!JSON.stringify(detail).includes('private.jpg'));
  const renewed = trial.replace('revision=1', 'revision=2');
  row = {...sample, videos: {trial: [{url: renewed}], main: [{url: full}]}};
  assert.deepEqual(await source.videos(postID, detail.blocks[1].id),
    [{url: renewed, format: 'hls', preferred: true}]);
});

test('MyFans resolves the same real post from recommendation, ranking and search', async () => {
  const source = myfansFixture(path => {
    if (path === '/api/v2/posts/' + postID) return sample;
    if (path === '/api/ranking/posts') return [{genre: {key: 'all'}, data: [{id: postID}]}];
    assert.ok(['/api/stream/posts/pick', '/api/stream/posts'].includes(path));
    return {data: [sample]};
  });
  for (const page of [await source.feed('recommend'), await source.feed('ranking'),
                      await source.search({keyword: 'demo'})]) {
    assert.equal(page.items.length, 1);
    const [preview] = page.items;
    assert.equal(preview.id, postID);
    assert.equal(preview.presentation, 'post');
    const detail = await source.detail(preview.id, preview);
    assert.equal(detail.blocks[1].id, preview.media[0].id);
  }
});

test('MyFans locks empty posts and cannot reuse formerly accessible attachments', async () => {
  let row = {...sample, visible: true, videos: {main: [{url: full}, {url: full + '?part=2'}]}};
  const source = myfansFixture(() => row);
  const preview = await source.detail(postID);
  assert.equal(preview.media[0].previewOnly, false);
  assert.equal((await source.videos(postID, preview.media[1].id))[0].url, full + '?part=2');
  await assert.rejects(source.videos(postID, '2'), errorCode('UNSUPPORTED'));
  row = {id: postID, visible: false};
  for (const locked of [await source.detail(postID), await source.detail(postID, preview)]) {
    assert.equal(locked.locked, true);
    assert.equal(locked.presentation, 'post');
    assert.equal(locked.text, '');
    assert.deepEqual(locked.media, []);
    assert.deepEqual(locked.blocks, []);
  }
  row = {...row, videos: {main: [{url: full}]}, images: sample.images};
  assert.deepEqual((await source.detail(postID)).media, []);
  await assert.rejects(source.videos(postID, '0'), errorCode('BLOCKED'));
});

test('MyFans keeps the original image private when only its thumbnail is public', async () => {
  const row = {id: postID, kind: 'image', visible: false,
    images: [{...sample.images[0], square_thumbnail_url: artwork}]};
  const source = myfansFixture(() => row);
  const locked = await source.detail(postID);
  assert.equal(locked.coverBlurred, true);
  assert.equal(locked.media[0].previewOnly, true);
  assert.equal(locked.blocks[0].url, artwork);
  assert.ok(!JSON.stringify(locked).includes('private.jpg'));
  row.visible = true;
  assert.equal((await source.detail(postID)).blocks[0].url, sample.images[0].url);
  await assert.rejects(source.videos(postID, '0'), errorCode('UNSUPPORTED'));
});

test('MyFans rejects malformed identities, unsupported media and wrong response shapes', async () => {
  const source = myfansFixture(() => assert.fail('invalid input reached HTTP'));
  for (const id of ['', '../posts', 'demo', postID + '?other=1']) {
    await assert.rejects(source.detail(id), errorCode('CONFIG'));
  }
  for (const id of ['', '-1', '0/1']) {
    await assert.rejects(source.videos(postID, id), errorCode('CONFIG'));
  }
  for (const row of [null, {}, {...sample, id: postID.slice(0, -1) + '2'},
                     {id: postID, visible: true, videos: {main: [{url: 'http://cdn.example.invalid/demo'}]}}]) {
    await assert.rejects(myfansFixture(() => row).detail(postID), errorCode('PARSE'));
  }
  for (const [status, code] of [[401, 'LOGIN_REQUIRED'], [403, 'BLOCKED'], [404, 'NOT_FOUND'], [502, 'HTTP']]) {
    await assert.rejects(myfansFixture(() => sample, status).detail(postID), errorCode(code));
  }
});

const yande = await loadSource('yandere.js');

function indexFixture(order, next = false) {
  const rows = [...order].reverse().map(id => ({
    id, tags: 'sample', created_at: 1700000000 + id, rating: id % 2 ? 'q' : 's',
    preview_url: 'https://example.org/preview.jpg', file_url: 'https://example.org/sample.jpg',
  }));
  const list = order.map(id => '<li id="p' + id + '"></li>').join('');
  const script = rows.map(p => 'Post.register(' + JSON.stringify(p) + ')').join('\n');
  return '<ul id="post-list-posts">' + list + '</ul><script>\n' + script + '\n</script>' +
    (next ? '<a rel="next" href="/post?page=2">Next</a>' : '');
}

test('yande.re defaults both discovery and browsing to newest uploads across ratings', async () => {
  const {manifest, def} = yande;
  const feed = manifest.feeds.find(f => f.key === manifest.defaultFeed);
  const options = Object.fromEntries(feed.options.map(o => [o.key, o.default]));
  assert.deepEqual(options, {rating: '', sort: 'latest'});
  const sorts = feed.options.find(o => o.key === 'sort').values;
  assert.deepEqual(sorts, [
    {value: 'latest', label: '最新上传'}, {value: 'date', label: '官网排序'}, {value: 'score', label: '最高评分'},
  ]);
  for (const translations of Object.values(manifest.i18n)) {
    assert.ok(sorts.every(o => translations[o.label]));
  }
  const rows = Array.from({length: 23}, (_, i) => ({
    id: 100 - i, created_at: 1700000000 - i, rating: i % 2 ? 's' : 'q', is_held: i === 1,
    preview_url: 'https://example.org/preview.jpg', file_url: 'https://example.org/sample.jpg',
  }));
  const source = {...def, api: async ({page, tags, limit}) => {
    assert.equal(tags, 'order:id_desc');
    assert.equal(limit, 20);
    return rows.slice((page - 1) * limit, page * limit);
  }};
  for (const req of [{}, {options}, {options: {sort: ''}}]) {
    const first = await source.feed(feed.key, req);
    assert.deepEqual(first.items.map(p => p.id), rows.slice(0, 20).map(p => String(p.id)));
    assert.equal(first.hasNext, true);
  }
  const second = await source.feed(feed.key, {options, page: 2});
  assert.deepEqual(second.items.map(p => p.id), ['80', '79', '78']);
  assert.equal(second.hasNext, false);
});

test('yande.re preserves the website order and pagination for the existing date option', async () => {
  const {manifest, def} = yande;
  const options = {rating: '', sort: 'date'};
  const requests = [];
  const source = {...def, http: {async get(url, {params}) {
    assert.equal(url, 'https://yande.re/post');
    requests.push(params);
    return {ok: true, body: params.page ? indexFixture([42, 44]) : indexFixture([81, 53, 54], true)};
  }}};
  const page = await source.feed(manifest.defaultFeed, {options, page: 1});
  assert.deepEqual(page.items.map(x => x.id), ['81', '53', '54']);
  assert.ok(page.items.every(x => x.uploaded));
  assert.equal(page.hasNext, true);
  const second = await source.feed(manifest.defaultFeed, {options, page: 2});
  assert.deepEqual(second.items.map(x => x.id), ['42', '44']);
  assert.equal(second.hasNext, false);
  assert.deepEqual(requests, [{}, {page: 2}]);
});

test('yande.re honors explicit rating, score limits and search overrides', async () => {
  const {def} = yande;
  const source = {...def, indexPage: (page, tags) => ({page, tags}),
    api: async params => { assert.equal(params.tags, 'rating:safe order:score'); return []; }};
  const selected = {options: {sort: 'date', rating: 'safe'}, common: {score: {min: 0, max: 5}}};
  assert.deepEqual(await source.feed('popular', selected), {page: 1, tags: 'rating:safe score:0..5'});
  assert.deepEqual(await source.search({keyword: 'demo order:id rating:safe', filters: {sort: 'date'}}),
    {page: 1, tags: 'demo rating:safe'});
  await source.feed('popular', {options: {sort: 'score', rating: 'safe'}});
  const queries = [];
  const custom = {...def, api: async params => { queries.push(params.tags); return []; }};
  await custom.feed('popular', {options: {rating: 'safe'}, common: {score: {min: 2}}});
  await custom.search({keyword: 'demo order:score', filters: {sort: 'latest'}});
  await custom.search({keyword: 'demo order:score'});
  assert.deepEqual(queries, ['rating:safe order:id_desc score:2..', 'demo order:id_desc', 'demo order:score']);
  await assert.rejects(source.feed('popular', {options: {sort: 'unknown'}}), errorCode('CONFIG'));
  await assert.rejects(source.feed('popular', {options: {rating: 'unknown'}}), errorCode('CONFIG'));
});

test('yande.re distinguishes empty pages from broken listing data', async () => {
  const read = body => ({...yande.def, http: {get: async () => ({ok: true, body})}})
    .feed('popular', {options: {sort: 'date'}});
  const empty = await read('<div id="post-list">Nobody here but us chickens!</div>');
  assert.deepEqual(empty, {items: [], page: 1, hasNext: false});
  await assert.rejects(read('<html>Redirecting</html>'), errorCode('PARSE'));
  await assert.rejects(read(indexFixture([24]).replace('id="p24"', 'id="p25"')), errorCode('PARSE'));
  await assert.rejects(read(indexFixture([24]).replace('{"id":24', '{"id":alert(24)')), errorCode('PARSE'));
});

test('latest tabs use each source’s chronological route and keep popularity separate', async () => {
  const iwara = (await loadSource('iwara.js')).def;
  const queries = [];
  const mock = {...iwara, api: async (_, params) => {
    queries.push(params);
    return {limit: 20, count: 0, results: []};
  }};
  await mock.feed('latest', {page: 2});
  await mock.feed('popular', {page: 1});
  assert.deepEqual(queries, [{sort: 'date', page: 1, limit: 20, rating: 'all'}, {sort: 'views', page: 0, limit: 20, rating: 'all'}]);
  for (const [key, route] of [['xvideos', '/'], ['thumbzilla', '/browse/time/'], ['pornhub', '/video?o=mr']]) {
    const {def} = await loadSource(key + '.js');
    const source = {...def, listing: (url) => url};
    assert.equal(await source.feed('latest', {page: 1}), new URL(route, def.BASE).href);
  }
});

test('SupJav opens weekly popular without a duplicate recent tab and keeps search separate', async () => {
  const {manifest, def, call} = await loadSource('supjav.js');
  assert.equal(manifest.defaultFeed, 'hot');
  assert.equal(manifest.feeds[0].label, '本周热门');
  assert.deepEqual(manifest.feeds.map(feed => feed.key),
    ['hot', 'today-hot', 'monthly-hot', 'chinese', 'uncensored', 'categories']);
  const requests = [];
  def.http.get = async (url, {params}) => {
    requests.push([new URL(url).pathname, params]);
    return {ok: true, body: '<div class="pagination"><a href="/zh/popular/page/2/">2</a></div>'};
  };
  assert.equal((await call('feed', manifest.defaultFeed, {})).hasNext, true);
  assert.equal((await call('feed', manifest.defaultFeed, {page: 2})).hasNext, false);
  await call('ranking', 'today-hot', {});
  await call('ranking', 'monthly-hot', {});
  await call('feed', 'chinese', {});
  await call('search', {keyword: 'demo', page: 1});
  await call('search', {keyword: 'demo', page: 2});
  assert.deepEqual(requests, [
    ['/zh/popular', {sort: 'week'}], ['/zh/popular/page/2', {sort: 'week'}],
    ['/zh/popular', {sort: 'day'}], ['/zh/popular', {sort: 'month'}],
    ['/zh/category/chinese-subtitles', {}], ['/zh', {s: 'demo'}],
    ['/zh/page/2', {s: 'demo'}]
  ]);
});

test('SupJav can open the first verified work and select its requested part from the separate player response', async () => {
  const {def, call} = await loadSource('supjav.js');
  const work = '123', url = 'https://supjav.com/zh/123.html';
  const first = 'A'.repeat(32), second = 'B'.repeat(32);
  const replies = [
    '<div class="archive-title"><h1>Demo &amp; Recording</h1></div>' +
      '<div class="cd-server"></div>'.repeat(2),
    '<div class="cd-server"><a class="btn-server" data-link="' + first + '">EVS</a></div>' +
      '<div class="cd-server"><a class="btn-server" data-link="' + second + '">VAS</a></div>'
  ];
  def.http.get = async address => {
    assert.equal(address, url);
    assert.ok(replies.length);
    return {ok: true, body: replies.shift()};
  };
  const result = await call('detail', work, {id: work, cover: '/cover.jpg'});
  assert.equal(result.title, 'Demo & Recording');
  assert.equal(result.cover, 'https://supjav.com/cover.jpg');
  assert.deepEqual(result.chapters.map(c => c.id), ['1', '2']);
  // Keep the player and the manifest/segment checks offline.
  const hls = 'https://video.example.org/demo.m3u8';
  const seen = [];
  def.line = async (name, id) => {
    assert.deepEqual([name, id], ['VAS', second]);
    return [new URL(hls)];
  };
  def.http.request = async request => {
    seen.push(request.url);
    if (request.url === hls) return {ok: true, status: 200, body: '#EXTM3U\n#EXTINF:1,\nsegment.ts\n'};
    assert.equal(request.headers.Range, 'bytes=0-15');
    return {ok: true, status: 206};
  };
  const lines = await call('videos', work, result.chapters[1].id);
  assert.deepEqual(lines.map(line => line.url), [hls]);
  assert.deepEqual(seen, [hls, 'https://video.example.org/segment.ts']);
  assert.equal(replies.length, 0);
});

const mgsOrigin = 'https://sp.mgstage.com';
const mgsGate = '<html><body id="entry"><a href="javascript:goSite();">Confirm</a></body></html>';
const mgsBoard = `<div id="rank_list"><div class="ranking-content">
  <div class="ranking-content-l"><img data-src="//image.mgstage.com/demo.jpg"></div>
  <div class="ranking-content-r"><a href="/product/product_detail/DEMO-001/">
    <p class="rank-num">1位</p><p class="title">Demo</p>
  </a></div></div></div>`;

test('MGStage resumes only the original mobile ranking after a 200 confirmation document', async () => {
  const {def, call} = await loadSource('catalog-mgs.js');
  const requests = [];
  def.http.get = async (url, {mode}) => {
    requests.push([mode, url]);
    return {ok: true, url, body: mode === 'browser' ? mgsBoard : mgsGate};
  };
  const page = await call('ranking', 'sales', {page: 1});
  const week = mgsOrigin + '/ranking/ranking.php?id=week';
  assert.deepEqual(requests, [['auto', week], ['browser', week]]);
  assert.deepEqual(page.items, [{id: 'DEMO-001', rank: 1, title: 'Demo', keyword: 'DEMO-001',
    cover: 'https://image.mgstage.com/demo.jpg', url: mgsOrigin + '/product/product_detail/DEMO-001/', kind: 'work'}]);
  assert.equal(page.hasNext, false);
  assert.deepEqual((await call('ranking', 'sales', {page: 2})).items, []);
  assert.equal(requests.length, 2);
});

test('MGStage keeps verified channel, period and legacy detail reads on the same origin', async () => {
  const {def, call} = await loadSource('catalog-mgs.js');
  const requests = [];
  def.http.get = async (url, {mode}) => {
    requests.push([mode, url]);
    return {ok: true, url, body: url.includes('/ranking/') ? mgsBoard :
      '<div id="content"><h1>Demo</h1><a class="sample-image-wrap" href="https://image.mgstage.com/1.jpg"></a></div>'};
  };
  for (const channel of ['', 'mgs_', 'shiroutotv_', 'nanpatv_', 'luxutv_']) {
    for (const period of ['day', 'week', 'month']) {
      await call('ranking', 'sales', {options: {channel, period}});
      assert.deepEqual(requests.splice(0), [['auto', mgsOrigin + '/ranking/ranking.php?id=' + channel + period]]);
    }
  }
  for (const path of ['/product/product_detail/DEMO-001/', '/monthly/luxutv/video/DEMO-001/']) {
    const d = await call('metadataDetail', 'DEMO-001', {url: 'https://www.mgstage.com' + path});
    assert.deepEqual(requests.splice(0), [['auto', mgsOrigin + path]]);
    assert.equal(d.url, mgsOrigin + path);
    assert.equal(d.images[0].url, 'https://image.mgstage.com/1.jpg');
  }
  for (const url of ['/monthly/luxutv/video/DEMO-0010/', 'https://example.org/product/product_detail/DEMO-001/']) {
    await assert.rejects(call('metadataDetail', 'DEMO-001', {url}), errorCode('CONFIG'));
  }
  assert.equal(requests.length, 0);
});

test('MGStage stops on a persistent gate and distinguishes blocked or malformed boards', async () => {
  const {def, call} = await loadSource('catalog-mgs.js');
  for (const [body, code, expected] of [[mgsGate, 'CONFIRM_REQUIRED', 2],
    ['<title>403 Forbidden</title>', 'BLOCKED', 1], ['<main></main>', 'PARSE', 1]]) {
    let count = 0;
    def.http.get = async url => { count++; return {ok: true, url, body}; };
    await assert.rejects(call('ranking', 'sales', {}), errorCode(code));
    assert.equal(count, expected);
  }
});

test('catalogue descriptions retain line and paragraph breaks without loading HTML resources', async () => {
  const {def, call} = await loadSource('catalog-fanza.js');
  def.query = async () => ({ppvContent: {
    id: 'demo01', title: 'Demo',
    description: 'Title<br>Line 1<br><br>Line 2<br/><br/><br/>Line 3<p>Last</p><script>unwanted()</script>',
    packageImage: {mediumUrl: 'https://images.example.org/demo.jpg'},
    sampleImages: [{imageUrl: 'https://images.example.org/small.jpg', largeImageUrl: 'https://images.example.org/large.jpg'}],
  }});
  const item = await call('metadataDetail', 'demo01');
  assert.equal(item.description, 'Title\nLine 1\n\nLine 2\n\nLine 3\n\nLast');
  assert.equal(item.cover, 'https://images.example.org/demo.jpg');
  assert.deepEqual(item.images, [{url:'https://images.example.org/large.jpg', thumbnail:'https://images.example.org/small.jpg'}]);
  const html = globalThis.Park.html;
  assert.deepEqual(html.paragraphs(html.parse('<body><p>A</p><p>B</p></body>').querySelector('body')), ['A', 'B']);
});
