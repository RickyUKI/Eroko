import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

const gallery = await loadSource('nudecosplay.js');
const voice = await loadSource('hentaiasmr.js');
const video = await loadSource('supjav.js');

// All content is synthetic. Fail if the plugin tries to fetch a second page or any media.
function reply(url, body) {
  const requests = [];
  Park.__native.request = async request => {
    requests.push(request.url);
    return {status: 200, url: request.url, headers: {}, body};
  };
  return () => assert.deepEqual(requests, [url]);
}

test('NudeCosplay keeps gallery images on the declared CDN without granting it site access', async () => {
  assert.deepEqual(gallery.manifest.domains, ['nudecosplay.biz']);
  assert.deepEqual(gallery.manifest.imageNetwork, {
    mode: 'browser', origin: 'https://mitaku.net', domains: ['mitaku.net']
  });
  const urls = Array.from({length: 36}, (_, i) => 'https://mitaku.net/wp-content/uploads/demo/' + i + '.jpg');
  const post = {
    id: 7174, categories: [1790], title: {rendered: 'Demo'}, featured_media: 0,
    link: 'https://nudecosplay.biz/demo/',
    content: {rendered: urls.map(url => '<a href="' + url + '"><img src="' + url + '"></a>').join('')}
  };
  const check = reply('https://nudecosplay.biz/wp-json/wp/v2/posts/7174?_embed=wp%3Aterm%2Cwp%3Afeaturedmedia', JSON.stringify(post));
  const detail = await gallery.call('detail', '7174');
  assert.equal(detail.cover, urls[0]);
  assert.deepEqual(detail.thumbnails, urls);
  assert.deepEqual((await gallery.call('chapter', '7174')).pages.map(item => item.url), urls);
  check();
});

test('Hentai ASMR ignores lazy placeholders and keeps the first usable approved image', async () => {
  assert.deepEqual(voice.manifest.imageNetwork, {
    mode: 'browser', origin: 'https://hentaiasmr.moe', domains: ['hentaiasmr.moe']
  });
  const check = reply('https://hentaiasmr.moe/?filter=popular', [
    '<article class="loop-video"><a href="/one.html" title="One">',
    '<img data-src="/spacer.gif" data-lazy-src="/covers/one.webp" src="/blank.png"></a></article>',
    '<article class="loop-video"><a href="/two.html" title="Two">',
    '<img data-src="https://other.invalid/no.jpg" src="//blogger.googleusercontent.com/demo.webp"></a></article>'
  ].join(''));
  const feed = await voice.call('feed', 'browse', {page: 1});
  assert.deepEqual(feed.items.map(item => item.cover), [
    'https://hentaiasmr.moe/covers/one.webp', 'https://blogger.googleusercontent.com/demo.webp'
  ]);
  check();
});

test('Hentai ASMR detail falls back only to a matching preview and never requests the home page as an image', async () => {
  for (const candidate of ['', '/', 'https://other.invalid/demo.jpg', '/demo.html', '/placeholder.gif', 'data:image/gif;base64,AAAA']) {
    const check = reply('https://hentaiasmr.moe/demo.html', '<h1>Demo</h1><meta property="og:image" content="' + candidate + '">');
    const work = await voice.call('detail', 'demo', {id: 'demo', cover: '/covers/demo.webp'});
    assert.equal(work.cover, 'https://hentaiasmr.moe/covers/demo.webp');
    check();
  }
  const check = reply('https://hentaiasmr.moe/demo.html', '<h1>Demo</h1>');
  assert.equal((await voice.call('detail', 'demo', {id: 'other', cover: '/other.jpg'})).cover, '');
  check();
});

test('Hentai ASMR prefers valid work metadata and keeps query parameters intact', async () => {
  const check = reply('https://hentaiasmr.moe/demo.html',
    '<h1>Demo</h1><meta property="og:image" content="/"><meta name="twitter:image" content="https://img.hentaiasmr.moe/art.webp?w=512&amp;h=640">');
  const result = await voice.call('detail', 'demo', {id: 'demo', cover: '/preview.png'});
  assert.equal(result.cover, 'https://img.hentaiasmr.moe/art.webp?w=512&h=640');
  check();
});

test('SupJav limits browser fallback to its own site and resolves lazy thumbnails relative to the list page', async () => {
  assert.deepEqual(video.manifest.domains, ['supjav.com', 'lk1.supremejav.com']);
  assert.deepEqual(video.manifest.imageNetwork, {
    mode: 'browser', origin: 'https://supjav.com', domains: ['supjav.com']
  });
  const card = (href, attrs) => '<div class="post"><h3><a href="' + href + '">Demo</a></h3><img class="thumb" ' + attrs + '></div>';
  const check = reply('https://supjav.com/zh/popular?sort=week', [
    card('/zh/123.html', 'data-original="data:image/gif;base64,AAAA" data-src="covers/a.webp" src="/loading.gif"'),
    card('124.html', 'data-original="/placeholder.jpg" data-lazy-src="//supjav.com/b.webp"'),
    card('https://supjav.com/zh/125.html', 'src="https://cdn.example.org/c.jpg"'),
    card('https://other.invalid/126.html', 'src="/wrong.jpg"'),
    card('127.html', 'src="javascript:alert(1)"'),
  ].join(''));
  const feed = await video.call('feed', 'hot', {page: 1});
  assert.deepEqual(feed.items.map(({id, cover}) => [id, cover]), [
    ['123', 'https://supjav.com/zh/covers/a.webp'],
    ['124', 'https://supjav.com/b.webp'],
    ['125', 'https://cdn.example.org/c.jpg']
  ]);
  check();
});

test('SupJav details prefer real lazy images, then metadata and previews for the same video', async () => {
  const page = (image, meta = '') => '<div class="archive-title"><h1>Demo</h1></div>' +
    '<div class="video-wrap"><img class="img" ' + image + '></div><meta property="og:image" content="' + meta + '">';
  for (const [body, id, expected] of [
    [page('data-original="../a.webp" src="/loading.gif"', '/b.jpg'), '123', 'https://supjav.com/a.webp'],
    [page('src="/spacer.gif"', '/b.jpg'), '123', 'https://supjav.com/b.jpg'],
    [page('src="/zh/123.html"', '/'), '123', 'https://supjav.com/c.jpg'],
    [page('src="null"', 'http://supjav.com/b.jpg'), '456', '']
  ]) {
    const check = reply('https://supjav.com/zh/123.html', body);
    const work = await video.call('detail', '123', {id, cover: '/c.jpg'});
    assert.equal(work.cover, expected);
    check();
  }
});
