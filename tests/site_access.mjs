import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

test('bundled sign-in capabilities match the Apple account directory', async t => {
  t.mock.method(Park.__native, 'request', async () => assert.fail('catalog inspection must be offline'));
  const index = JSON.parse(await readFile(new URL('../assets/sources/index.json', import.meta.url), 'utf8'));
  const methods = {};
  for (const {key, file} of index.sources) {
    const {manifest, def} = await loadSource(file);
    const {account} = manifest;
    if (!account) continue;
    if (key === 'telegram') {
      assert.equal(account.type, 'session');
      assert.equal(account.loginUrl, 'https://web.telegram.org/k/');
      assert.deepEqual(account.fields, []);
      assert.deepEqual(account.localStorageKeys, []);
      assert.equal(def.account.login, undefined);
      assert.equal(typeof def.account.status, 'function');
      assert.equal(typeof def.account.logout, 'function');
      methods[key] = 'telegramWeb';
    } else if (account.type !== 'cookies') {
      assert.ok(account.fields.length, key);
      methods[key] = account.type;
    } else if (account.localStorageKeys?.length) {
      methods[key] = 'unavailable';
    } else {
      methods[key] = 'web';
      for (const address of [account.loginUrl, account.cookieUrl]) {
        const url = new URL(address);
        assert.equal(url.protocol, 'https:', key);
        assert.equal(url.port + url.username + url.password, '', key);
        assert.ok(manifest.domains.some(domain => url.hostname === domain ||
          url.hostname.endsWith('.' + domain)), key);
      }
    }
    if (['cool18', 'storiesonline'].includes(key)) {
      assert.equal(!!manifest.capabilities.status, false, key);
    } else {
      assert.equal(manifest.capabilities.status, true, key);
      assert.equal(typeof def.account.logout, 'function', key);
    }
  }
  assert.deepEqual(methods, {
    ehentai: 'web', missav: 'web', porn91: 'web', pixiv: 'web', reddit: 'web', x: 'web',
    cool18: 'web', storiesonline: 'web', galgamex: 'web', cycg: 'web', 'catalog-fc2': 'web',
    'metadata-javdb': 'web', pica: 'password', jm: 'password', iwara: 'password',
    telegram: 'telegramWeb', fansly: 'unavailable',
  });
});

test('Telegram Web never creates a native session and old accounts can still sign out', async t => {
  t.mock.method(Park.__native, 'request', async () => assert.fail('status must be local'));
  const {def} = await loadSource('telegram.js');
  const state = new Map();
  const source = {store: state};
  assert.equal(def.account.status.call(source).loggedIn, false);
  state.set('account', {name: 'test'});
  state.set('session', {test: true});
  assert.equal(def.account.status.call(source).loggedIn, true);
  def.account.logout.call(source);
  assert.equal(state.get('account'), null);
  assert.equal(state.get('session'), null);
  assert.equal(def.account.status.call(source).loggedIn, false);
});

function fixture(t) {
  const response = {status: 200, data: {}};
  t.mock.method(Park.__native, 'request', async ({url}) => ({
    url, headers: {}, status: response.status,
    body: JSON.stringify(typeof response.data === 'function' ? response.data(new URL(url)) : response.data),
  }));
  return response;
}

async function failure(key, method, ...args) {
  const result = await Park.invoke(key, method, args);
  assert.equal(result.ok, false);
  return result.error;
}

async function restricted(key, access, method, ...args) {
  const error = await failure(key, method, ...args);
  assert.equal(error.code, 'LOGIN_REQUIRED');
  assert.equal(error.access, access);
}

test('SOOP flags restricted rooms and chat without reclassifying room passwords', async t => {
  const response = fixture(t);
  await loadSource('soop.js');
  response.data = {CHANNEL: {RESULT: -6}};
  await restricted('soop', 'SUBSCRIPTION', 'detail', 'demo/12345');
  response.data = {CHANNEL: {RESULT: 1, BNO: '12345', BJID: 'demo', BSTATUS: 'BROADING',
    CATE: 130000, HASH_TAGS: ['섹시댄스'], GRADE: 1}};
  await restricted('soop', 'SUBSCRIPTION', 'liveChat', 'demo/12345');
  response.data = {CHANNEL: {RESULT: 1, BPWD: 'Y'}};
  const error = await failure('soop', 'detail', 'demo/12345');
  assert.equal(error.code, 'AUTH');
  assert.equal(Object.hasOwn(error, 'access'), false);
});

test('both SOOP video sources label authentication, subscription and paid restrictions', async t => {
  const response = fixture(t);
  for (const key of ['soop_recording', 'soop_shortvideo']) {
    const {def} = await loadSource(key + '.js');
    for (const restriction of [{adult_status: 'notLogin'}, {is_paid: true}, {is_ppv: true}, {sub_upload_type: 1}]) {
      response.data = {result: 1, data: {title_no: '12345', file_type: def.FILE_TYPE,
        vod_category: '00130000', hash_tags: ['여캠', '섹시', '댄스'], ...restriction}};
      await restricted(key, 'SUBSCRIPTION', 'detail', '12345');
    }
  }
});

test('SWAG marks paid content while keeping the list exclusion behavior', async t => {
  const response = fixture(t);
  const {call, manifest} = await loadSource('swag_shortvideo.js');
  const id = 'a'.repeat(24);
  response.data = url => url.pathname === '/messages/' + id ? {unlockPrice: 1} : [{id}];
  await restricted(manifest.key, 'UNLOCK', 'detail', id);
  const page = await call('feed', manifest.defaultFeed, {page: 1});
  assert.deepEqual(page.items, []);
});

test('shared directory response codes 401 and 403 denote a restricted directory', async t => {
  const response = fixture(t);
  for (const key of ['asmrgay', 'asmrmoon']) {
    const {manifest} = await loadSource(key + '.js');
    for (const code of [401, 403]) {
      response.data = {code};
      await restricted(key, 'DIRECTORY', 'feed', manifest.defaultFeed, {page: 1});
    }
  }
});

test('only unsupported login and HTTP 401 get a fallback hint on sources without accounts', async t => {
  const response = fixture(t);
  response.status = 401;
  const {manifest} = await loadSource('jasmr.js');
  await restricted('jasmr', 'NO_ACCOUNT', 'feed', manifest.defaultFeed, {page: 1});
  await loadSource('soop.js');
  const error = await failure('soop', 'detail', 'demo/12345');
  assert.equal(error.code, 'HTTP');
  assert.equal(error.status, 401);
  assert.equal(error.access, 'NO_ACCOUNT');
  response.status = 403;
  const denied = await failure('soop', 'detail', 'demo/12345');
  assert.equal(denied.code, 'HTTP');
  assert.equal(denied.status, 403);
  assert.equal(Object.hasOwn(denied, 'access'), false);
});

test('the bridge only passes known login hints and does not override account-backed failures', async () => {
  const key = 'access_fixture';
  const detail = (code, access) => {
    throw Park.error(code, 'demo', {access, status: 401, params: {count: 2}});
  };
  Park.register({key, detail});
  await Park.setup(key);
  await restricted(key, 'NO_ACCOUNT', 'detail', 'LOGIN_REQUIRED', 'unexpected');
  Park.register({key, account: {type: 'cookies'}, detail});
  await Park.setup(key);
  for (const [code, access] of [['LOGIN_REQUIRED', 'NO_ACCOUNT'], ['LOGIN_REQUIRED', 'unexpected'],
    ['LOGIN_REQUIRED', ['UNLOCK']], ['HTTP', 'SUBSCRIPTION'], ['AUTH', 'DIRECTORY']]) {
    const error = await failure(key, 'detail', code, access);
    assert.equal(error.code, code);
    assert.equal(error.message, 'demo');
    assert.deepEqual(error.params, {count: '2'});
    assert.equal(Object.hasOwn(error, 'access'), false);
  }
});
