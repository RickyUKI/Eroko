import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

test('store skips clean flushes and combines synchronous writes into one durable snapshot', async t => {
  const {def: {store}} = await loadSource('pixiv.js', {data: {mode: 'a'}});
  const writes = [];
  t.mock.method(Park.__native, 'persist', (...args) => writes.push(args));
  store.set('mode', 'a');
  store.set('absent', null);
  for (let n = 0; n < 50; n++) await store.flush();
  assert.equal(writes.length, 0);
  store.set('mode', 'b');
  store.set('list', [1]);
  store.set('mode', null);
  await store.flush();
  await store.flush();
  assert.deepEqual(writes, [['pixiv', {list: [1]}, true]]);
});

test('store serializes overlapping writes and retries failed snapshots without losing newer data', async t => {
  const {def: {store}} = await loadSource('pixiv.js');
  const writes = [];
  let release, fail = false;
  t.mock.method(Park.__native, 'persist', async (key, data) => {
    writes.push(data);
    if (writes.length === 1) await new Promise(resolve => { release = resolve; });
    if (fail) throw new Error('disk');
  });
  store.set('n', 1);
  const first = store.flush();
  await Promise.resolve();
  store.set('n', 2);
  const second = store.flush();
  assert.deepEqual(writes, [{n: 1}]);
  release();
  await Promise.all([first, second]);
  assert.deepEqual(writes, [{n: 1}, {n: 2}]);
  fail = true;
  store.set('n', 3);
  await assert.rejects(store.flush(), /disk/);
  fail = false;
  await store.flush();
  assert.deepEqual(writes.at(-1), {n: 3});
  const count = writes.length;
  await store.flush();
  assert.equal(writes.length, count);
});

test('Fansly migrates the legacy media cache once and drops in-memory entries at logout', async t => {
  const writes = [];
  t.mock.method(Park.__native, 'persist', (key, data) => writes.push(data));
  const id = '10000000000000001';
  const {def, call} = await loadSource('fansly.js', {data: {fanslyClientId: id, media: {[id]: {}}}});
  await def.store.flush();
  assert.deepEqual(writes, [{fanslyClientId: id}]);
  const entry = {id, access: true, fetchedAt: Date.now(), media: {location: 'https://cdn.example.org/demo.mp4'}};
  def.remember([entry]);
  assert.equal(await def.loadMedia(id), entry);
  await def.store.flush();
  assert.equal(writes.length, 1);
  await call('account.logout');
  await def.store.flush();
  assert.equal(writes.length, 2);
  assert.deepEqual(writes[1], {fanslyLoggedIn: false});
  t.mock.method(def, 'api', async () => []);
  await assert.rejects(def.loadMedia(id), {code: 'NOT_FOUND'});
});
