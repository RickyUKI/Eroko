import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const id = '1234567';
const room = (host, stream = id) => ({
  id, streamName: stream, username: 'demo', country: 'jp', broadcastGender: 'female',
  isLive: true, status: 'public',
  hlsPlaylist: 'https://' + host + '/hls/' + stream + '/master/' + stream + '_240p.m3u8?preview=demo'
});

async function fixture(t) {
  const source = await loadSource('stripchat_asia.js');
  const state = {models: [room('old.example.org')], pages: [], details: 0, chatPaths: [],
    websocket: {url: 'wss://websocket-sp-v6.stripchat.com/connection/websocket', token: 'demo-ticket'}};
  const previous = Park.__native.request;
  t.after(() => { Park.__native.request = previous; });
  Park.__native.request = async req => {
    const url = new URL(req.url);
    let body;
    if (url.pathname === '/api/front/models') {
      const [[tag]] = JSON.parse(url.searchParams.get('filterGroupTags'));
      state.pages.push([tag, url.searchParams.get('offset')]);
      const models = tag === 'tagLanguageJapanese' ? state.models : [];
      body = {models, totalCount: models.length};
    } else if (url.pathname === '/api/front/v3/config/static') {
      body = {fallbackDomains: ['cdn.example.org']};
    } else if (url.pathname === '/api/front/v3/config/initial-dynamic') {
      state.chatPaths.push(url.searchParams.get('requestPath'));
      body = {initialDynamic: {websocket: state.websocket}};
    } else if (url.pathname === '/api/front/v2/models/' + id + '/cam') {
      state.details++;
      body = {user: {user: room('profile.example.org')}, cam: {...room('room.example.org'), isCamAvailable: true}};
    } else {
      throw Error('Unexpected request');
    }
    return {status: 200, headers: {}, url: req.url, body: JSON.stringify(body)};
  };
  return {state, store: source.def.store, feed: () => source.call('feed', 'asia', {page: 3}),
    chat: () => source.call('liveChat', id),
    event: (current, event) => source.call('liveChatEvent', current, event),
    play: () => source.call('videos', id, '_')};
}

test('live retry refreshes only the original list page and uses the current stream and host', async t => {
  const {feed, play, state, store} = await fixture(t);
  assert.equal((await feed()).items.length, 1);
  const first = await play();
  assert.equal(new URL(first[0].url).hostname, 'old.example.org');
  assert.equal(first[0].preferred, true);
  assert.equal(state.pages.length, 3);
  assert.ok(!JSON.stringify(store.get('rooms')).includes('preview=demo'));

  state.models = [room('new.example.org', '7654321')];
  const retry = await play();
  assert.deepEqual(state.pages.slice(3), [['tagLanguageJapanese', '40']]);
  assert.equal(state.details, 0);
  assert.equal(new URL(retry[0].url).hostname, 'new.example.org');
  assert.equal(new URL(retry[0].url).pathname, '/hls/7654321/master/7654321_auto.m3u8');
  assert.ok(retry.some(line => new URL(line.url).hostname === 'edge-hls.cdn.example.org'));
  state.models = [{...room('new.example.org'), status: 'private', isLive: false}];
  await assert.rejects(play(), {code: 'UNSUPPORTED'});
  assert.equal(state.details, 0);
});

test('a room no longer on the same page uses the fresh public room host, not an unrelated stream', async t => {
  const {feed, play, state} = await fixture(t);
  await feed();
  await play();
  state.models = [{...room('other.example.org'), id: '7654321'}];
  const retry = await play();
  assert.equal(state.details, 1);
  assert.equal(new URL(retry[0].url).hostname, 'room.example.org');
});

test('old entries cannot evict a newly listed smaller room ID or supply a stale first play', async t => {
  const {feed, play, state, store} = await fixture(t);
  store.set('rooms', Object.fromEntries(Array.from({length: 300}, (_, n) => [
    3000000 + n, {at: Date.now() - (n === 0 ? 3600000 : 2000)}
  ])));
  state.models.push({...room('private.example.org'), status: 'private'});
  await feed();
  const rooms = store.get('rooms');
  assert.equal(rooms[id].host, 'old.example.org');
  assert.equal(Object.keys(rooms).length, 300);
  assert.ok(!rooms['3000000']);
  rooms[id].at = Date.now() - 120000;
  store.set('rooms', rooms);
  state.models = [room('recent.example.org')];
  const first = await play();
  assert.equal(new URL(first[0].url).hostname, 'recent.example.org');
});

test('chat checks the current public list and subscribes without requesting room history', async t => {
  const {state, store, feed, play, chat, event} = await fixture(t);
  await feed();
  await play();
  state.models[0].username = 'updated';
  const desc = await chat();
  assert.equal(desc.transport, 'websocket');
  assert.deepEqual(state.pages.slice(3), [['tagLanguageJapanese', '40']]);
  assert.equal(state.details, 0);
  assert.deepEqual(state.chatPaths, ['/updated']);
  const open = await event(desc.state, {type: 'open'});
  assert.deepEqual(open.send.map(JSON.parse), [{id: 1, connect: {token: 'demo-ticket'}}]);
  assert.ok(!('token' in open.state));

  const channel = 'newChatMessage@' + id;
  const packet = (body, target = channel, modelId = id) => ({push: {channel: target, pub: {data: {
    message: {modelId, id: body, type: 'text', details: {body}}
  }}}});
  const frames = (current, ...packets) => event(current, {type: 'message', data: packets.map(p => JSON.stringify(p)).join('\n')});
  const connect = await frames(open.state, {id: 1, connect: {}});
  assert.deepEqual(connect.send.map(JSON.parse), [{id: 2, subscribe: {channel}}]);
  const ack = await frames(connect.state, packet('early'), {id: 2, subscribe: {publications: [packet('old').push.pub]}});
  assert.equal(ack.connected, true);
  assert.deepEqual(ack.messages, []);
  const live = await frames(ack.state, {}, packet('wrong channel', 'another'), packet('wrong room', channel, '7654321'),
    packet('hello'), packet('hello'));
  assert.deepEqual(live.send, ['{}']);
  assert.deepEqual(live.messages, [{id: id + ':hello', text: 'hello'}]);
  assert.deepEqual((await frames(live.state, packet('hello'))).messages, []);
  assert.doesNotMatch(JSON.stringify(store.all()), /demo-ticket|hello|updated/);
});

test('chat refuses unavailable rooms before requesting a guest ticket and rejects unapproved hosts', async t => {
  const {state, feed, chat} = await fixture(t);
  await feed();
  for (const changes of [{status: 'private'}, {isLive: false}, {isDeleted: true}, {isCamAvailable: false}, {username: ''}]) {
    state.models = [{...room('new.example.org'), ...changes}];
    await assert.rejects(chat(), {code: 'UNSUPPORTED'});
  }
  assert.equal(state.details, 0);
  assert.deepEqual(state.chatPaths, []);
  state.models = [room('new.example.org')];
  state.websocket.url = 'wss://other.example.org/connection/websocket';
  await assert.rejects(chat(), {code: 'PARSE'});
});

test('chat still checks the public room directly when the listing position is unavailable', async t => {
  const {state, chat} = await fixture(t);
  assert.equal((await chat()).state.roomId, id);
  assert.equal(state.details, 1);
  assert.deepEqual(state.chatPaths, ['/demo']);
});
