import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const {call} = await loadSource('gamcore.js');
const route = 'https://gamcore.com/search?q=demo';
const query = () => Park.invoke('gamcore', 'search', [{keyword: 'demo', page: 1}]);
const challenge = '<script id="anubis_challenge" type="application/json">{}</script><main id="anubis-main"></main>';
function reply(body, url = route) {
  let calls = 0;
  Park.__native.request = async request => {
    assert.equal(request.url, route);
    assert.equal(request.method, 'GET');
    calls += 1;
    return {status: 200, headers: {}, body, url};
  };
  return () => calls;
}

test('Gamcore requests site confirmation only for a real gate on the site origin', async () => {
  const count = reply(challenge);
  const result = await query();
  assert.equal(result.error.code, 'CONFIRM_REQUIRED');
  assert.equal(result.error.url, route);
  assert.equal(count(), 1);
  reply(challenge, 'https://invalid.example/search');
  const redirected = await query();
  assert.equal(redirected.error.code, 'PARSE');
  assert.equal(redirected.error.url, undefined);
});

test('Gamcore normal result may mention CAPTCHA without being a challenge', async () => {
  reply('<meta name="robots"><div class="h-captcha"></div><div class="all_items"><div class="item"><h3><a href="/games/demo">Demo</a></h3></div></div><a href="/search?q=demo&amp;page=2">Next</a>');
  const page = await call('search', {keyword: 'demo'});
  assert.equal(page.items.length, 1);
  assert.equal(page.items[0].id, 'demo');
  assert.equal(page.hasNext, true);
});

test('Gamcore explicit no matches is distinct from missing structure', async () => {
  reply('<div class="all_items"><form id="search-form"></form><p>Demo did not match anything.</p></div>');
  assert.equal((await query()).value.items.length, 0);
  reply('<main id="anubis-main"></main>');
  assert.equal((await query()).error.code, 'PARSE');
});
