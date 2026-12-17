import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

await loadSource('yandex.js');
const home = 'https://yandex.com/images/search';
const demo = {mimeType: 'image/png', base64:'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M/wHwAF/gL+FhY3YQAAAABJRU5ErkJggg=='};
const search = () => Park.invoke('yandex', 'reverseSearch', [demo]);
function reply(url, body, status = 200) {
  let calls = 0;
  Park.__native.request = async req => {
    assert.equal(req.method, 'POST');
    assert.equal(new URL(req.url).origin, 'https://yandex.com');
    calls += 1;
    return {status, headers: {}, body, url};
  };
  return () => calls;
}
function state(sites) {
  const payload = JSON.stringify({initialState: {cbirSites: {sites}}});
  return '<div class="Root" id="ImagesApp-demo" data-state=\'' + payload + '\'></div>';
}

test('Yandex regional unavailability never retries or exposes upload tokens', async () => {
  const count = reply('https://yandex.com/portal/back-soon?region_search_redirect=demo-secret', '<main class="message"></main>');
  const result = await search();
  assert.equal(result.error.code, 'BLOCKED');
  assert.equal(JSON.stringify(result).includes('demo-secret'), false);
  assert.equal(count(), 1);
});

test('Yandex plain maintenance, gateway failure and malformed payload remain distinct', async () => {
  reply('https://yandex.com/portal/back-soon/', '');
  assert.equal((await search()).error.code, 'NETWORK');
  const calls = reply(home, 'Bad Gateway', 502);
  const res = await search();
  assert.equal(res.error.code, 'HTTP');
  assert.equal(res.error.status, 502);
  assert.equal(calls(), 1);
  reply(home, '<main>Unknown structure</main>');
  assert.equal((await search()).error.code, 'PARSE');
});

test('Yandex original image-search state supports empty and populated pages', async () => {
  reply(home, state([]));
  assert.equal((await search()).value.length, 0);
  reply(home, state([{title:'Geometric demo', url:'https://example.org/demo', thumb:{url:'https://example.org/demo.png'}}]));
  const result = await search();
  assert.equal(result.value[0].title, 'Geometric demo');
  assert.equal(result.value[0].images.length, 1);
  reply('https://example.org/portal/back-soon', state([]));
  assert.equal((await search()).error.code, 'BLOCKED');
});
