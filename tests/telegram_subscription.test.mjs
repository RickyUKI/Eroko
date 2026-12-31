import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const history = (rows, more = false) => `<html><body>
  <div data-post="Example_News/30"><div class="tgme_widget_message_text">Outside</div></div>
  <div class="tgme_channel_history">${rows}</div>
  ${more ? '<a class="tme_messages_more"></a>' : ''}
</body></html>`;
const text = (ref, message) => `<div data-post="${ref}"><div class="tgme_widget_message_text">${message}</div></div>`;

async function fixture(t, pages) {
  t.mock.method(Park.__native, 'request', async ({url, headers, method}) => {
    assert.equal(method, 'GET');
    assert.equal(headers.Cookie, '');
    assert.ok(pages.has(url), url);
    const page = pages.get(url);
    return {url, status: 200, headers: {}, ...(typeof page === 'string' ? {body: page} : page)};
  });
  return loadSource('telegram.js');
}

test('Telegram public posts keep mixed-case channel text, photos and clips without including other channels', async t => {
  const {call} = await fixture(t, new Map([
    ['https://t.me/s/example_news', history(`
      ${text('Example_News/15', 'News\nDetails')}
      ${text('example_news/14', 'Second post')}
      <div data-post="EXAMPLE_NEWS/13">
        <a class="tgme_widget_message_photo_wrap" style="background-image:url('https://example.invalid/cover.jpg')"></a>
      </div>
      <div data-post="example_news/12"><video src="https://example.invalid/clip.mp4" poster="https://example.invalid/poster.jpg"></video></div>
      ${text('Example_News/11', '  ')}
      ${text('other/10', 'Unrelated')}
      ${text('Example_News/9/extra', 'Malformed')}
    `, true)],
  ]));
  for (const input of ['@EXAMPLE_NEWS', 'https://t.me/Example_News', 'https://t.me/s/example_news']) {
    assert.equal((await call('updateSubscriptions.normalize', 'posts', input)).id, 'example_news');
  }
  const page = await call('subscription.posts', '@Example_News', {});
  assert.deepEqual(page.items.map(p => p.id), ['15', '14', '13', '12']);
  assert.equal(page.items[0].title, 'News');
  assert.equal(page.items[0].text, 'News\nDetails');
  assert.equal(page.items[0].url, 'https://t.me/Example_News/15');
  assert.deepEqual(page.items[0].media, []);
  assert.equal(page.items[2].media[0].url, 'https://example.invalid/cover.jpg');
  assert.equal(page.items[3].media[0].preview, 'https://example.invalid/poster.jpg');
  assert.equal(page.cursor, '11');
  assert.equal(page.hasNext, true);
  const album = await call('subscription.media', {target: 'example_news'}, {page: 1});
  assert.deepEqual(album.items.map(p => p.id), ['13', '12']);
  assert.equal(album.cursor, page.cursor);
  const check = await call('updateSubscriptions.check', {target: 'example_news', dimension: 'posts'});
  assert.deepEqual(check.items.map(p => p.id), page.items.map(p => p.id));
});

test('Telegram text-only pages advance album cursors and restricted pages remain unavailable', async t => {
  const {call} = await fixture(t, new Map([
    ['https://t.me/s/news?before=60', history(text('News/42', 'Public announcement'), true)],
    ['https://t.me/s/news?before=42', history(text('News/20', 'End'))],
    ['https://t.me/s/closed', '<html><body>Unavailable</body></html>'],
  ]));
  const album = await call('subscription.media', {target: 'news'}, {page: 2, cursor: '60'});
  assert.deepEqual(album.items, []);
  assert.equal(album.cursor, '42');
  assert.equal(album.hasNext, true);
  const next = await call('subscription.posts', 'news', {cursor: album.cursor});
  assert.equal(next.items[0].title, 'End');
  assert.equal(next.hasNext, false);
  for (const name of ['closed', 'channel:12345']) {
    await assert.rejects(call('subscription.posts', name, {}), {code: 'LOGIN_REQUIRED'});
  }
});

test('Telegram distinguishes unavailable previews, missing channels and HTTP failures', async t => {
  const response = {status: 200, body: history(text('News/1', 'Ignore on failure'))};
  await fixture(t, new Map([['https://t.me/s/news', response]]));
  for (const [status, code] of [
    [401, 'LOGIN_REQUIRED'], [403, 'LOGIN_REQUIRED'], [404, 'NOT_FOUND'], [410, 'NOT_FOUND'],
    [400, 'HTTP'], [429, 'HTTP'], [500, 'HTTP'], [503, 'HTTP'],
  ]) {
    response.status = status;
    for (const [method, args] of [
      ['subscription.posts', ['news', {}]],
      ['subscription.media', [{target: 'news'}, {page: 1}]],
      ['updateSubscriptions.check', [{dimension: 'posts', target: 'news'}]],
    ]) {
      const result = await Park.invoke('telegram', method, args);
      assert.equal(result.ok, false);
      assert.equal(result.error.code, code, method);
      assert.equal(result.error.status, status);
    }
  }
});

test('Telegram keeps landing pages separate from malformed public histories', async t => {
  const pages = new Map();
  const {call} = await fixture(t, pages);
  const url = 'https://t.me/s/news';
  pages.set(url, {url: 'https://t.me/news', body: text('News/15', 'Outside the history')});
  await assert.rejects(call('subscription.posts', 'news', {}), {code: 'LOGIN_REQUIRED'});
  for (const row of [
    text('News/abc', 'Bad number'),
    text('Other/20', 'Different channel'),
    '<div class="tgme_widget_message">Missing message identifier</div>',
  ]) {
    pages.set(url, history(row));
    await assert.rejects(call('updateSubscriptions.check', {dimension: 'posts', target: 'news'}), {code: 'PARSE'});
  }
  pages.set(url, history(''));
  assert.deepEqual(await call('subscription.posts', 'news', {}), {items: [], cursor: null, hasNext: false});
  pages.set(url, history(text('News/12', ''), true));
  assert.deepEqual(await call('subscription.posts', 'news', {}), {items: [], cursor: '12', hasNext: true});
});

test('Telegram preserves transport errors without attempting a login', async t => {
  const request = t.mock.method(Park.__native, 'request', async () => {
    throw Park.error('NETWORK', '连接失败', {diagnostics: {reason: 'DNS'}});
  });
  await loadSource('telegram.js');
  const result = await Park.invoke('telegram', 'subscription.posts', ['news', {}]);
  assert.equal(result.error.code, 'NETWORK');
  assert.equal(result.error.diagnostics.reason, 'DNS');
  assert.equal(request.mock.callCount(), 1);
});

// Exercise the source entry with an in-memory RPC fixture. Keep the production
// bundle free of test entry points and never create an actual MTProto client.
import {readFileSync} from 'node:fs';
import {EventEmitter} from 'node:events';
import {runInNewContext} from 'node:vm';

function telegramFixture(handler) {
  const source = readFileSync(new URL('../assets/sources/telegram_entry.mjs', import.meta.url), 'utf8')
    .replace(/^import .+;$/gm, '');
  const host = {error: Park.error, register(def) { this.__pending = def; }, enableUpdateSubscriptions() {}};
  return runInNewContext(source + '\nrpc = fixtureRpc; ({comments, joined, peer, Transport})',
    {Park: host, EventEmitter, URL, btoa, atob, setTimeout, clearTimeout, fixtureRpc: handler});
}

test('Telegram handles both album edges and rejects incomplete or mismatched histories', async () => {
  const post = (id, group = '82') => ({_: 'message', id, peer_id: {channel_id: 1}, grouped_id: group});
  const original = post(12);
  let nearby, edge;
  const {comments} = telegramFixture(async (_, method, params) => {
    if (method === 'contacts.resolveUsername') return {peer: {channel_id: 1}, chats: [{_: 'channel', id: 1, access_hash: '5'}]};
    if (method === 'channels.getMessages') return {messages: [original]};
    assert.equal(method, 'messages.getHistory');
    return params.limit === 1 ? {messages: edge} : nearby;
  });
  const load = () => comments({}, 'group:82', {context: {url: 'https://t.me/news/12'}});
  nearby = {messages: [original, post(11), post(10, '7')], count: 100};
  edge = [original];
  await assert.rejects(load(), {code: 'UNSUPPORTED'});
  edge = [post(15, '83')];
  await assert.rejects(load(), {code: 'PARSE'});
  nearby = {messages: [post(14, '7'), post(13), original], count: 100};
  edge = [];
  await assert.rejects(load(), {code: 'UNSUPPORTED'});
  nearby = {messages: [post(14, '7'), post(13), original], count: 100, inexact: true};
  await assert.rejects(load(), {code: 'PARSE'});
  nearby = {messages: [post(14, '7'), post(13)], count: 2};
  await assert.rejects(load(), {code: 'PARSE'});
});

test('Telegram advances past forbidden rows without making them subscription targets or walking past a hit', async () => {
  for (const hash of ['9', undefined]) {
    let pages = 0;
    const {joined, peer} = telegramFixture(async (_, method, params) => {
      assert.equal(method, 'messages.getDialogs');
      pages++;
      if (pages === 2) {
        assert.equal(params.offset_peer.channel_id, hash ? 2 : 1);
        return {_: 'messages.dialogs', dialogs: [], chats: []};
      }
      return {_: 'messages.dialogsSlice', dialogs: [1, 2].map(id => ({_: 'dialog', top_message: id, peer: {channel_id: id}})),
        messages: [1, 2].map(id => ({id, date: 42, peer_id: {channel_id: id}})),
        chats: [{_: 'channel', id: 1, access_hash: '5'}, {_: 'channelForbidden', id: 2, access_hash: hash}]};
    });
    assert.equal((await peer({}, 'channel:1')).channel_id, 1);
    assert.equal(pages, 1);
    pages = 0;
    const result = await joined({});
    assert.equal(pages, 2);
    assert.equal(result.length, 1);
    assert.equal(result[0].id, 'channel:1');
  }
});

test('Telegram transport cancellation keeps the session usable for the next invocation', async () => {
  const {Transport} = telegramFixture();
  const failures = [];
  const transport = new Transport({id: 1}, {http: {post: async () => {throw Park.error('CANCELLED', '取消');}}},
    error => failures.push(error.code));
  await transport.send(new Uint8Array());
  assert.deepEqual(failures, ['CANCELLED']);
  assert.equal(transport.isAvailable, true);
  let replies = 0;
  transport.source = {http: {post: async () => ({ok: true, body: 'AQI='})}};
  transport.on('message', () => replies++);
  await transport.send(new Uint8Array());
  assert.equal(replies, 1);
  transport.close();
});
