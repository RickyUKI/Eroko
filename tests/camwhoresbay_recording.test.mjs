import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const source = await loadSource('camwhoresbay_recording.js');
const id = '123/sample';
const origin = 'https://www.camwhoresbay.com';
const page = origin + '/videos/' + id + '/';
const player = fields => '<script>var flashvars = {' + fields + '};</script>';

function responses(...bodies) {
  const requests = [];
  Park.__native.request = async req => {
    requests.push(req);
    const body = bodies.shift();
    if (typeof body === 'number') return {status: body, headers: {}, url: page, body: ''};
    if (body && typeof body === 'object') return {url: req.url, body: '', ...body};
    return {status: 200, headers: {}, url: page, body};
  };
  return requests;
}

test('the public file handoff resolves once per quality, refreshing on a new play', async () => {
  const html = player(
    "video_url: '/get_file/1/360.mp4', video_url_text: '360p', " +
    "video_alt_url: '/get_file/2/720.mp4?quality=hd', video_alt_url_text: '720p', " +
    "video_alt_url2: '/get_file/1/360.mp4', video_alt_url2_text: '480p'");
  const first = 'https://edge.cdntrex.com/file?quality=360&value=a%2Fb';
  const second = 'https://edge.cdntrex.com/file?quality=720';
  const redirect = location => ({status: 302, headers: {location}});
  const requests = responses(html, redirect(first), redirect(second), html,
    redirect(first + '&refresh=1'), redirect(second));
  const options = await source.call('videos', id, '_');
  assert.deepEqual(options.map(x => [x.url, x.quality, x.preferred]), [[first, 360, false], [second, 720, true]]);
  for (const option of options) assert.deepEqual(option.headers, {Referer: origin + '/'});
  const refreshed = await source.call('videos', id, '_');
  assert.equal(refreshed[0].url, first + '&refresh=1');
  assert.deepEqual(requests.map(x => x.method), ['GET', 'HEAD', 'HEAD', 'GET', 'HEAD', 'HEAD']);
  assert.match(requests[1].url, /\/get_file\/1\/360\.mp4\?rnd=\d+$/);
  assert.equal(requests[2].url, origin + '/get_file/2/720.mp4?quality=hd');
  for (const request of requests.filter(x => x.method === 'HEAD')) {
    assert.equal(new URL(request.url).origin, origin);
    assert.equal(request.followRedirects, false);
    assert.equal(request.headers.Referer, page);
  }
});

test('a file handoff never follows a login, an unexpected origin, or an explicit refusal', async () => {
  const html = player("video_url: '/get_file/1/file.mp4'");
  for (const location of ['http://edge.cdntrex.com/file', 'https://cdntrex.com.example.org/file',
    'https://127.0.0.1/file', '/login', 'https://user@edge.cdntrex.com/file', '']) {
    const log = responses(html, {status: 302, headers: {location}});
    await assert.rejects(source.call('videos', id, '_'), {code: 'PARSE'});
    assert.equal(log.length, 2);
  }
  for (const status of [401, 403]) {
    const log = responses(html, status);
    await assert.rejects(source.call('videos', id, '_'), {code: 'BLOCKED'});
    assert.equal(log.length, 2);
  }
});

test('missing qualities do not discard other valid files and outside MP4s stay untouched', async () => {
  const requests = responses(player(
    "video_url: '/get_file/1/360.mp4', video_url_text: '360p', " +
    "video_alt_url: '/get_file/1/720.mp4', video_alt_url_text: '720p', " +
    "video_alt_url2: 'https://other.example.org/get_file/1/1080.mp4', video_alt_url2_text: '1080p'"),
    404, 405);
  const options = await source.call('videos', id, '_');
  assert.deepEqual(options.map(x => x.quality), [720, 1080]);
  assert.equal(options[1].preferred, true);
  assert.equal(options[0].headers.Referer, page);
  assert.equal(options[1].url, 'https://other.example.org/get_file/1/1080.mp4');
  assert.equal(requests.length, 3);
});

test('recordings expose each declared MP4 quality once and refresh addresses on retry', async () => {
  const requests = responses(
    '<div class="item private">Other item</div>' + player(
      "video_alt_url: '/480.mp4', video_alt_url_text: '480p', " +
      "video_url: '/360.mp4?first', video_url_text: '360p', " +
      "video_alt_url2_text: '720p', video_alt_url2: 'https://media.example.org/720.mp4', " +
      "video_alt_url3: '/1080.mp4', video_alt_url3_text: '1080p', " +
      "video_alt_url4: '/same.mp4', video_alt_url4_text: '480p', " +
      "video_alt_url5: '/1080.mp4', video_alt_url5_text: '1440p'"),
    player('video_url: "/360.mp4?second", video_url_text: "360P"'));
  const options = await source.call('videos', id, '_');
  assert.deepEqual(options.map(x => [x.quality, x.label, x.preferred]), [
    [360, '360P', false], [480, '480P', false], [720, '720P', false], [1080, '1080P', true],
  ]);
  assert.equal(options[0].url, origin + '/360.mp4?first');
  assert.equal(options[0].headers.Referer, page);
  assert.equal(options[2].headers.Referer, origin + '/');
  const refreshed = await source.call('videos', id, '_');
  assert.equal(refreshed.length, 1);
  assert.equal(refreshed[0].url, origin + '/360.mp4?second');
  assert.deepEqual(requests.map(r => r.url), [page, page]);
  assert.ok(requests.every(r => r.headers['Cache-Control'] === 'no-cache'));
});

test('recordings keep a single unlabeled original and ignore unsafe or unrelated media', async () => {
  responses(
    '<script>video_url: "/ad.mp4"</script>' + player(
      "video_url: '/original.mp4', video_alt_url: 'http://example.org/wrong.mp4', video_alt_url_text: '720p', " +
      "video_alt_url2: 'https://127.0.0.1/private.mp4', video_alt_url2_text: '480p', " +
      "video_alt_url3: '/preview.jpg', video_alt_url3_text: '360p'"));
  const lines = await source.call('videos', id, '_');
  assert.deepEqual(lines.map(x => x.url), [origin + '/original.mp4']);
  assert.equal(lines[0].label, '原画');
  assert.equal(lines[0].preferred, true);
});

test('the highest available level wins even when qualities are out of order or a higher file is unavailable', async () => {
  const html = player("video_url: '/source.mp4', " +
    "video_alt_url: '/720.mp4', video_alt_url_text: '720p', " +
    "video_alt_url2: '/360.mp4', video_alt_url2_text: '360p', " +
    "video_alt_url3: '/get_file/1/1080.mp4', video_alt_url3_text: '1080p'");
  for (const missing of [403, 404, {status: 200, confirmationRequired: true}]) {
    responses(html, missing);
    const lines = await source.call('videos', id, '_');
    assert.deepEqual(lines.map(x => x.quality), [0, 720, 360]);
    assert.deepEqual(lines.filter(x => x.preferred).map(x => x.quality), [720]);
  }
});

test('file confirmation never opens a temporary link and restrictive referrer policies stay in force', async () => {
  const html = player("video_url: '/get_file/1/360.mp4?original=1'");
  responses(html, {status: 200, confirmationRequired: true});
  await assert.rejects(source.call('videos', id, '_'), {code: 'BLOCKED'});
  responses(html, {status: 302, headers: {
    Location: 'https://cdn.cdntrex.com/media', 'Referrer-Policy': 'no-referrer',
  }});
  const [file] = await source.call('videos', id, '_');
  assert.equal(file.url, origin + '/get_file/1/360.mp4?original=1');
});

test('the original player uses the validated work page without requesting a media link', async () => {
  const requests = responses();
  const web = await source.call('webVideo', id, '_');
  assert.equal(web.url, page);
  for (const bad of ['123/../../other', '123/sample?q=x', 'https://example.org/', '123/sample#test']) {
    await assert.rejects(source.call('webVideo', bad, '_'));
  }
  assert.equal(requests.length, 0);
});

test('recordings stop on private players, explicit refusals and unsupported pages', async () => {
  const requests = responses(
    '<div class="player-holder"><div class="no-player">Private video. Log in.</div></div>' +
      player("video_url: '/other.mp4'"),
    403,
    '<h1>Title</h1>');
  for (const code of ['BLOCKED', 'HTTP', 'UNSUPPORTED']) {
    await assert.rejects(source.call('videos', id, '_'), {code});
  }
  assert.deepEqual(requests.map(r => r.url), [page, page, page]);
});
