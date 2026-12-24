import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

test('Recording catalogue, work and first playback use plain page GETs, media keeps the work referrer', async () => {
  const {call} = await loadSource('koreanbj_recording.js');
  const root = 'https://ww1.koreanbj.club/';
  const id = '%ED%95%9C-demo', work = root + 'video/' + id + '/';
  const requests = [], previous = Park.__native.request;
  const home = '<title>Korean BJ</title><article class="loop-video"><a href="' + work +
    '" title="Demo"></a><div class="post-thumbnail"><img src="/demo.jpg"></div></article>';
  const detail = '<h1>Demo</h1><meta property="og:image" content="' + root + 'demo.jpg">';
  const choice = '<video id="player"><source src="' + root + 'videos/42.mp4"></video>';
  try {
    Park.__native.request = async request => {
      requests.push(request);
      return {url:request.url, status:200, headers:{}, body:[home, detail, choice][requests.length - 1]};
    };
    const result = await call('feed', 'popular', {page:1});
    assert.equal(result.items[0].id,id);
    const selected = await call('detail',id,result.items[0]);
    assert.equal(selected.url,work);
    const lines = await call('videos',id);
    assert.equal(lines[0].url,root+'videos/42.mp4');
    assert.equal(lines[0].headers.Referer,work);
    assert.deepEqual(requests.map(r=>r.url), [root+'?filter=most-viewed',work,work]);
    for (const r of requests) {
      assert.equal(r.method,'GET');
      assert.equal(r.body,undefined);
      assert.deepEqual(Object.keys(r.headers || {}),[]);
    }
  } finally { Park.__native.request = previous; }
});
