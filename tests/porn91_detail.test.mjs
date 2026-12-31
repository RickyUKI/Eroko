import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const home = 'https://91porn.com/';
const id = 'demo01', url = home + 'view_video.php?viewkey=' + id;
const media = 'https://cdn.example.org/demo.mp4';
const thumbnail = 'https://cdn.example.org/thumb/123_1.jpg';

const declaration = markup => 'document.write(strencode2("' +
  Buffer.from(markup).toString('hex').replace(/../g, '%$&') + '"))';

test('91 chooses the work declaration before the current preroll and retains multiple declared qualities', async t => {
  const {call} = await loadSource('porn91.js');
  let body;
  const requests = [];
  t.mock.method(Park.__native, 'request', async request => {
    requests.push(request.url);
    return {url, status: 200, headers: {}, body};
  });
  const declared = declaration('<source src="/movie.php?v=1&amp;x=2" type="application/x-mpegURL">' +
    '<source src="/main-720.mp4">');
  const wrong = '<script>' + declaration('<source src="/wrong.mp4">') + '</script>';
  body = '<html><body><main><h1>Demo</h1><video id="vid" src="/temporary.mp4">' +
    '<source src="/loading.mp4"><script>' + declared + ';</script></video>' +
    '<aside>' + wrong + '</aside><div class="related">' + wrong + '</div><div hidden>' + wrong + '</div>' +
    '<div class="ad">' + wrong + '</div><!--' + wrong + '--></main></body></html>';
  const options = await call('videos', id);
  assert.deepEqual(options.map(line => line.url), [home + 'movie.php?v=1&x=2', home + 'main-720.mp4']);
  assert.equal(options[0].format, 'hls');
  assert.equal(options[0].preferred, true);
  assert.equal(options[1].preferred, false);
  assert.deepEqual(requests, [url]);
  body = declared;
  assert.deepEqual((await call('videos', id)).map(line => line.url), options.map(line => line.url));
  body = '<div id="vid"><video src="/temporary.mp4"></video><script>' + declared + '</script></div>';
  assert.deepEqual((await call('videos', id)).map(line => line.url), options.map(line => line.url));
  body = '<main><h1>Demo</h1><video src="/temporary.mp4" data-setup=\'{"sources":[{"src":"/main-720.mp4"},' +
    '{"src":"/main-480.mp4"},{"src":"/wrong.mp4","isAd":true}]}\'><source src="/main-720.mp4"></video></main>';
  assert.deepEqual((await call('videos', id)).map(line => line.url), [home + 'main-720.mp4', home + 'main-480.mp4']);
});

test('91 preserves WebKit selection across old and normalized snapshots without trusting a new marker', async t => {
  const {call} = await loadSource('porn91.js');
  let body;
  t.mock.method(Park.__native, 'request', async () => ({url, status: 200, headers: {}, body}));
  const preferred = home + 'movie.php?id=2&x=3';
  const projected = '<source src="/movie.php?id=2&amp;x=3" type="application/vnd.apple.mpegurl">';
  const open = '<html><body><main><h1>Demo</h1><div id="vid" class="video-js"><video src="' +
    home + 'movie.php?id=2&amp;x=3">';
  const close = '</video></div><div class="vjs-ad-playing"><video id="player" hidden src="/decoy.mp4"></video></div></main></body></html>';
  for (const rows of [
    '<source src="/temporary.mp4">' + projected,
    projected + '<source src="/720.mp4">' + projected,
    '<source data-ad src="/temporary.mp4">' + projected + '<source src="/480.mp4">',
  ]) {
    body = open + rows + close;
    const options = await call('videos', id);
    assert.equal(options[0].url, preferred);
    assert.equal(options[0].format, 'hls');
    assert.equal(options[0].preferred, true);
    assert.equal(options.length, 2);
    assert.equal(options[1].preferred, false);
  }
  // A legacy snapshot may still have the same preroll on both elements.
  body = open + projected + '<script>' + declaration('<source src="/real.mp4">') + '</script>' + close;
  assert.deepEqual((await call('videos', id)).map(item => item.url), [home + 'real.mp4']);
  body = open + '<source src="/720.mp4"><source src="/480.mp4">' + close;
  assert.deepEqual((await call('videos', id)).map(item => item.url), [home + '720.mp4', home + '480.mp4']);
  body = open + projected + close.replace('</main>', '<p>请先登录后观看</p></main>');
  await assert.rejects(call('videos', id), {code: 'LOGIN_REQUIRED'});
});

test('91 ignores retired Video.js ad layers without accepting a live break or a second content player', async t => {
  const {call} = await loadSource('porn91.js');
  let body;
  t.mock.method(Park.__native, 'request', async () => ({url, status: 200, headers: {}, body}));
  const work = '<video id="vid_html5_api" class="vjs-tech" src="/main.mp4"><source src="/main.mp4"></video>';
  const page = (extra, state = '') => '<main><h1>Demo</h1><div class="video-js ' + state + '">' + work +
    extra + '</div></main><div class="recommendations"><div class="vjs-ad-loading"><video src="/wrong.mp4"></video></div></div>';
  const ad = '<video src="/temporary.mp4"></video>';
  for (const layer of [
    '<div class="vjs-ad-container" hidden>' + ad + '</div>',
    '<div class="vjs-ad-container"><video hidden src="/temporary.mp4"></video></div>',
    '<div class="vjs-ad-container" aria-hidden="true">' + ad + '</div>',
    '<div class="vjs-ad-container" style="display:none">' + ad + '</div>',
    '<div style="visibility:hidden"><div class="vjs-ad-container">' + ad + '</div></div>',
    '<video data-ad hidden src="/temporary.mp4"></video>'
  ]) {
    body = page(layer);
    assert.deepEqual((await call('videos', id)).map(item => item.url), [home + 'main.mp4'], layer);
  }
  for (const markup of [
    page(ad), page('<div class="vjs-ad-container">' + ad + '</div>'),
    page('<video data-ad src="/temporary.mp4"></video>'), page('', 'vjs-ad-loading'),
    page('', 'vjs-ad-playing'), page('', 'vjs-ad-resuming')
  ]) {
    body = markup;
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'}, markup);
  }
  body = page('<div class="vjs-ad-container" hidden>' + ad + '</div>').replace('<main>', '<main><p>请先登录后观看</p>');
  await assert.rejects(call('videos', id), {code: 'LOGIN_REQUIRED'});
});

test('91 excludes the same ad across direct, scripted and configured URLs', async t => {
  const {call} = await loadSource('porn91.js');
  let body;
  t.mock.method(Park.__native, 'request', async () => ({url, status: 200, headers: {}, body}));
  const ad = home + 'temporary.mp4';
  const script = '<script>' + declaration('<source src="/temporary.mp4">') + '</script>';
  for (const markup of [
    '<video src="' + ad + '"><source data-ad src="/temporary.mp4"></video>',
    '<video src="' + ad + '" data-setup=\'{"sources":[{"src":"/temporary.mp4","isAd":true}]}\'>' +
      '<source src="/temporary.mp4">' + script + '</video>',
    '<div class="video-js vjs-ad-container"><video src="/temporary.mp4"></video></div>' + script,
    '<div class="video-js vjs-ad-resuming"><video src="/temporary.mp4"></video></div>' + script
  ]) {
    body = '<div id="videodetails"><h4>Demo</h4>' + markup + '</div>';
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'}, markup);
  }
  body = '<div id="vid"><video src="' + ad + '" data-src="/full.mp4"><source data-ad src="/temporary.mp4">' +
    script + '</video></div>';
  assert.deepEqual((await call('videos', id)).map(item => item.url), [home + 'full.mp4']);
});

test('91 never treats ad mode, unrelated script text or an ad-only player as the work', async t => {
  const {call} = await loadSource('porn91.js');
  let body;
  t.mock.method(Park.__native, 'request', async () => ({url, status: 200, headers: {}, body}));
  const encoded = declaration('<source src="/movie.mp4">');
  const script = '<script>' + encoded + '</script>';
  for (const mode of ['flag', 'vjs-ad-playing', 'vjs-ad-loading']) {
    body = '<html' + (mode === 'flag' ? ' data-eroko-91-preroll="1"' : '') + '><body><main><h1>Demo</h1>' +
      '<div id="vid" class="video-js ' + mode + '"><video src="/temporary.mp4">' +
      '<source src="/movie.mp4">' + script + '</video></div></main></body></html>';
    assert.equal((await call('detail', id)).title, 'Demo');
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  }
  body = '<html data-eroko-91-preroll="1"><body><main><h1>Demo</h1></main></body></html>';
  assert.equal((await call('detail', id)).title, 'Demo');
  await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  for (const noise of [
    '<!--' + script + '-->', '<script>// ' + encoded + '</script>', '<script>/* ' + encoded + ' */</script>',
    '<script type="application/json">' + encoded + '</script>', '<script src="/external.js">' + encoded + '</script>',
    '<section class="related-videos">' + script + '</section>', '<div data-ad>' + script + '</div>',
    '<div class="comments">' + script + '</div>', '<div style="display:none">' + script + '</div>',
    '<video id="secondary">' + script + '</video>', script + script,
    '<script>' + declaration('<div class="ad"><source src="/wrong.mp4"></div>') + '</script>'
  ]) {
    body = '<html><body><main><h1>Demo</h1><video id="vid"></video>' + noise + '</main></body></html>';
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'}, noise);
  }
  for (const source of ['/ad.mp4', '/ads/first.m3u8', '/static/advert-1.mp4', '/p/pre-roll_01.mp4',
    '/preroll/clip.mp4', '/%61ds/clip.mp4', 'https://ads.example.org/intro.mp4']) {
    body = '<main><h1>Demo</h1><video src="' + source + '"></video></main>';
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'}, source);
  }
  for (const source of ['/adventure.mp4', '/download/adult.mp4?ref=ad', '/short-10s.mp4']) {
    body = '<main><h1>Demo</h1><video duration="10" src="' + source + '"></video></main>';
    assert.equal((await call('videos', id))[0].url, home + source.slice(1));
  }
  body = '<main><h1>Demo</h1><p>需要付费后观看</p><video id="vid">' + script + '</video></main>';
  await assert.rejects(call('videos', id), {code: 'BLOCKED'});
  body = '<main><h1>Demo</h1><div class="paywall"></div><video id="vid">' + script + '</video></main>';
  await assert.rejects(call('videos', id), {code: 'BLOCKED'});
});

test('91 plays the rendered work or explicit streaming sources without advertising decoys', async t => {
  const {call} = await loadSource('porn91.js');
  let html;
  t.mock.method(Park.__native, 'request', async () => ({
    url, status: 200, headers: {}, body: '<html><body><main><h1>Demo</h1>' + html +
      '</main><aside><video src="https://cdn.example.org/wrong.mp4"></video></aside></body></html>',
  }));
  const stream = 'https://cdn.example.org/main/master.m3u8?track=1';
  for (const markup of [
    '<video src="blob:https://91porn.com/temporary"><source data-src="' + stream + '"></video>',
    '<video data-setup=\'{"sources":[{"src":"' + stream + '"}]}\'></video>',
    '<video id="vid" src="' + stream + '"><source src="' + stream + '"></video>',
    '<video-js><source src="//cdn.example.org/main/master.m3u8?track=1"></video-js>',
  ]) {
    html = markup;
    const lines = await call('videos', id);
    assert.equal(lines.length, 1);
    assert.equal(lines[0].url, stream);
    assert.equal(lines[0].format, 'hls');
    assert.equal(lines[0].headers.Referer, url);
  }
  html = '<video><source type="application/vnd.apple.mpegurl" src="/feed?key=1">' +
    '<source type="video/mp4" src="/file?key=2"></video>';
  const options = await call('videos', id);
  assert.notEqual(options[0].label, options[1].label);
  assert.equal(options[0].format, 'hls');
  assert.equal(options[1].url, home + 'file?key=2');
  html = '<div class="video-js vjs-error"><video class="vjs-tech" style="visibility:hidden" src="blob:https://91porn.com/tmp">' +
    '<source type="application/x-mpegURL" src="/watch.php?id=1&amp;v=2"></video></div>';
  const [source] = await call('videos', id);
  assert.equal(source.url, home + 'watch.php?id=1&v=2');
  assert.equal(source.format, 'hls');
  html = '<div class="video-js"><video id="vid" src="/wrong.mp4"></video><video></video></div>';
  await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  for (const [state, style] of [['vjs-ad-playing', ''], ['vjs-ad-loading', ''], ['vjs-ad-container', ''], ['', 'display:none']]) {
    html = '<div class="video-js ' + state + '"><video class="vjs-tech" style="' + style + '" src="/wrong.mp4"></video></div>';
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  }
  html = '<video src="/watch.php?id=1"></video>';
  await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  for (const value of ['javascript:bad()', 'blob:https://91porn.com/sample', 'https://localhost/a.m3u8',
     'https://media.test/a.mp4', 'https://media.example.org/a.mp4?access_token=test', 'https://media.example.org:8080/a.mp4',
     'https://cdn.example.org/page?name=file.mp4', 'http://cdn.example.org/file.mp4', 'https://name@cdn.example.org/a.mp4']) {
    html = '<video src="' + value + '"></video>';
    await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
  }
});

test('91 mobile work ignores stale hidden login, promotional and suggested players', async t => {
  const {call, def} = await loadSource('porn91.js');
  const key = '0123456789abcdef0123';
  const address = home + 'view_video.php?viewkey=' + key;
  await def.cookies.set(home, {fixture: 'demo'});
  t.after(() => def.cookies.clear(home));
  const player = '<video><source src="' + media + '"></video>';
  const unrelated = '<video id="vid" src="https://cdn.example.org/wrong.mp4"></video>';
  let body;
  t.mock.method(Park.__native, 'request', async request => {
    assert.equal(request.url, address);
    assert.equal(request.mode, 'browser');
    return {url: address, status: 200, headers: {}, body: '<html><body>' + body + '</body></html>'};
  });
  const login = '<form action="/login.php"><input type="password"></form>';
  for (const root of ['main', 'div role="main"']) {
    body = '<div style="display: none">' + login + unrelated + '</div><div class="ad">' + unrelated +
      '</div><' + root + '><h1>Mobile</h1>' + player + '<div class="related">' + unrelated + '</div></' + root.split(' ')[0] + '>';
    assert.equal((await call('detail', key)).title, 'Mobile');
    assert.equal((await call('videos', key))[0].url, media);
  }
  body = '<main><h1>Ambiguous</h1>' + player + player + '</main>';
  await assert.rejects(call('detail', key), {code: 'PARSE'});
  await assert.rejects(call('videos', key), {code: 'UNSUPPORTED'});
  body = '<main><h1>Mobile</h1><video src="/file.mp4?part=1"></video></main>' +
    '<section class="related-videos">' + unrelated + '</section>';
  assert.equal((await call('videos', key))[0].url, home + 'file.mp4?part=1');
  body = '<main><h1>Another item</h1></main><main>' + player + '</main>';
  await assert.rejects(call('detail', key), {code: 'PARSE'});
  for (const [barrier, code] of [[login, 'LOGIN_REQUIRED'], ['请确认您已满18岁', 'CONFIRM_REQUIRED'],
                                 ['您已达到今日观看上限', 'BLOCKED']]) {
    body = '<div class="container">' + barrier + '<a href="' + url + '">Other</a></div><main><h1>Preview</h1>' + player + '</main>';
    for (const method of ['detail', 'videos']) await assert.rejects(call(method, key), {code});
  }
});

test('91 recognizes the same player in detail and playback on mobile and rendered pages', async t => {
  const {call} = await loadSource('porn91.js');
  const card = {id, title: 'Listed', cover: thumbnail};
  let body;
  t.mock.method(Park.__native, 'request', async () => ({
    url, status: 200, headers: {}, body: '<html><body>' + body + '</body></html>',
  }));
  const encoded = Buffer.from('<source src="' + media + '">').toString('hex').replace(/../g, '%$&');
  for (const [markup, name] of [
    ['<div id="videodetails"><script>document.write(strencode2("' + encoded + '"))</script></div>', 'Listed'],
    ['<div id="vid" class="video-js"><video id="vid_html5_api" src="' + media + '"></video></div>', 'Listed'],
    ['<meta property="og:title" content="Original"><video><source src="' + media + '"></video>', 'Original'],
    ['<video-js id="player"><video src="' + media + '"></video></video-js>', 'Listed'],
    ['<div class="video-js"><video src="' + media + '"></video></div><div id="videodetails"><h4>Mobile</h4></div>', 'Mobile'],
  ]) {
    body = markup + '<aside><video id="vid" src="https://cdn.example.org/other.mp4"></video></aside>';
    assert.equal((await call('detail', id, card)).title, name);
    assert.equal((await call('videos', id))[0].url, media);
  }
  body = '<main>请先登录后观看。<div id="player"><video></video></div></main>';
  for (const method of ['detail', 'videos']) await assert.rejects(call(method, id, card), {code: 'LOGIN_REQUIRED'});
  body = '<main><aside>您已达到今日观看上限</aside><video id="vid"></video></main>';
  assert.equal((await call('detail', id, card)).title, 'Listed');
  body = '<aside><video id="vid" src="' + media + '"></video></aside>';
  await assert.rejects(call('detail', id, card), {code: 'PARSE'});
  await assert.rejects(call('videos', id), {code: 'UNSUPPORTED'});
});

test('91 uses the logged-in web session for detail and playback without requiring a poster', async t => {
  const {call, def} = await loadSource('porn91.js');
  await def.cookies.set(home, {fixture: 'demo'});
  t.after(() => def.cookies.clear(home));
  const methods = [];
  let body = '<nav><a href="/logout.php">退出</a></nav>';
  t.mock.method(Park.__native, 'request', async request => {
    assert.equal(request.method, 'GET');
    assert.equal(request.body, undefined);
    methods.push([request.url, request.mode]);
    return {url: request.url, status: 200, headers: {}, body: '<html><body>' + body + '</body></html>'};
  });
  assert.equal((await call('account.status')).loggedIn, true);
  body = '<div class="well"><a href="' + url + '"><img data-src="' + thumbnail +
    '"><span class="video-title">Card</span></a></div>';
  const {items: [item]} = await call('feed', 'recommend', {page: 1});
  assert.equal(item.id, id);
  methods.length = 0;
  body = '<div id="videodetails"><h2>Demo</h2><video src="' + media + '"></video></div>';
  const detail = await call('detail', id, item);
  assert.equal(detail.title, 'Demo');
  assert.equal(detail.cover, thumbnail);
  const [choice] = await call('videos', id);
  assert.equal(choice.url, media);
  assert.equal(choice.headers.Referer, url);
  assert.deepEqual(methods, [[url, 'browser'], [url, 'browser']]);
  assert.equal((await call('detail', id)).cover, undefined);
  assert.equal((await call('detail', id, {...item, id: 'other01'})).cover, undefined);
  body = '<div id="videodetails"><video poster="//cdn.example.org/poster.jpg"></video></div>';
  assert.equal((await call('detail', id, item)).title, 'Card');
  assert.equal((await call('detail', id, item)).cover, 'https://cdn.example.org/poster.jpg');
  await assert.rejects(call('detail', id, {...item, id: 'other01'}), {code: 'PARSE'});
  body = '<meta property="og:title" content="Demo OG"><meta property="og:image" content="/thumb/123.jpg">' +
    '<div id="videodetails"></div>';
  assert.equal((await call('detail', id)).cover, home + 'thumb/123.jpg');
  body = '<div id="videodetails"><h4>Demo</h4><video poster="javascript:bad()"></video></div>';
  assert.equal((await call('detail', id, {...item, cover: 'https://localhost/fake.jpg'})).cover, undefined);
  await def.cookies.clear(home);
  await call('detail', id);
  assert.deepEqual(methods.at(-1), [url, 'native']);
});

test('91 does not turn login, confirmation, quota, removed or unrelated pages into a playable work', async t => {
  const {call} = await loadSource('porn91.js');
  const card = {id, title: 'Card', cover: thumbnail};
  let body, address = url, status = 200;
  t.mock.method(Park.__native, 'request', async () => ({
    url: address, status, headers: {}, body: '<html><body>' + body + '</body></html>',
  }));
  for (const [message, code] of [
    ['Guests can watch videos only on selected days for free. Please log in or register.', 'LOGIN_REQUIRED'],
    ['请先登录后观看', 'LOGIN_REQUIRED'],
    ['您已达到今日观看上限', 'BLOCKED'],
    ['视频已被删除', 'NOT_FOUND'],
    ['<form id="challenge-form"></form>', 'CONFIRM_REQUIRED'],
  ]) {
    body = '<div id="videodetails"><h4>Demo</h4>' + message + '</div>';
    for (const method of ['detail', 'videos']) await assert.rejects(call(method, id, card), {code});
  }
  body = '<div class="well"><a href="' + url + '">Card</a></div>';
  await assert.rejects(call('detail', id, card), {code: 'PARSE'});
  body = '<div id="videodetails"><h4>Demo</h4><div id="v_desc">请先登录后观看</div></div>';
  assert.equal((await call('detail', id, card)).title, 'Demo');
  address = url + '&viewkey=other01';
  await assert.rejects(call('detail', id, card), {code: 'PARSE'});
  address = home + 'login.php';
  await assert.rejects(call('detail', id, card), {code: 'LOGIN_REQUIRED'});
  address = url;
  status = 401;
  await assert.rejects(call('detail', id, card), {code: 'LOGIN_REQUIRED'});
});

test('91 native detail shares one playback and the first comment page, expires and rejects a changed session', async t => {
  const {call, def} = await loadSource('porn91.js');
  const requests = [];
  let now = Date.now();
  t.mock.method(Date, 'now', () => now);
  t.mock.method(Park.__native, 'request', async request => {
    requests.push(request.mode);
    return {url, status: 200, headers: {}, body: '<div id="videodetails"><h4>Demo</h4><video src="' +
      media + '"></video></div><input id="VID" value="28"><div class="comment-divider">' +
      '<div class="comment-body" id="comment_format_101">Example</div></div>'};
  });
  await call('detail', id);
  assert.equal((await call('videos', id))[0].url, media);
  assert.equal((await call('comments', id)).items[0].id, '101');
  assert.deepEqual(requests, ['native']);
  await call('videos', id);
  assert.equal(requests.length, 2);
  now += 60001;
  await call('comments', id);
  assert.equal(requests.length, 3);
  await def.cookies.set(home, {fixture: 'demo'});
  t.after(() => def.cookies.clear(home));
  await call('videos', id);
  assert.deepEqual(requests, ['native', 'native', 'native', 'browser']);
});

test('91 ignores a malformed navigation link and still parses the valid category', async t => {
  const {def} = await loadSource('porn91.js');
  t.mock.method(Park.__native, 'request', async request => ({
    url: request.url, status: 200, headers: {}, body: '<nav><a href="https://[">bad</a>' +
      '<a href="/v.php?category=rf">Demo</a></nav>',
  }));
  assert.deepEqual(await def.filterOptions({scope: 'feed', feed: 'categories', filter: 'category'}),
    [{value: 'category=rf&viewtype=basic', label: 'Demo'}]);
});
