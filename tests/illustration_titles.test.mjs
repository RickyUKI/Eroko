import assert from 'node:assert/strict';
import test from 'node:test';
import {loadSource, Park} from '../tools/source-runner/host.mjs';

function respond(t, get) {
  const requests = [];
  t.mock.method(Park.__native, 'request', async req => {
    const url = new URL(req.url);
    requests.push(url);
    const value = get(url);
    return {status: 200, url: req.url, headers: {}, body: typeof value === 'string' ? value : JSON.stringify(value)};
  });
  return requests;
}

test('yande.re filters tagme before the title limit but preserves the tag and search query', async t => {
  const {manifest, call} = await loadSource('yandere.js');
  const rows = ['tagme', ' TAGME tagme ', 'sky tagme tagme_artist blue moon stars trees clouds water sea', ''].map((tags, i) =>
    ({id: 101 + i, tags, preview_url: 'https://yande.re/preview.jpg', file_url: 'https://yande.re/original.png'}));
  const requests = respond(t, url => {
    if (url.pathname === '/post') {
      return '<ul id="post-list-posts">' + rows.map(p => '<li id="p' + p.id + '"></li>').join('') +
        '</ul><script>\n' + rows.map(p => 'Post.register(' + JSON.stringify(p) + ');').join('\n') + '\n</script>';
    }
    return rows;
  });
  const expected = ['yande.re #101', 'yande.re #102', 'sky tagme_artist blue moon stars trees clouds water', 'yande.re #104'];
  for (const sort of ['latest', 'date', 'score']) {
    const page = await call('feed', manifest.defaultFeed, {options: {sort}});
    assert.deepEqual(page.items.map(item => item.title), expected);
  }
  const search = await call('search', {keyword: 'tagme'});
  assert.equal(requests.at(-1).searchParams.get('tags'), 'tagme');
  assert.deepEqual(search.items.map(item => item.title), expected);
  for (const item of search.items) {
    const detail = await call('detail', item.id);
    assert.equal(detail.title, item.title);
    assert.deepEqual(detail.tags, item.tags);
  }
  assert.equal(search.items[0].tags[0].keyword, 'tagme');
});

test('Gelbooru cards and details ignore site branding and standalone tagme, keeping multi-word tags', async t => {
  const {manifest, call} = await loadSource('gelbooru.js');
  const labels = new Map([
    ['201', 'tagme'], ['202', ' TAGME , tagme '], ['203', 'tagme, night sky, TagMe, tagme_artist, moon'],
    ['204', 'landscape, blue sky'], ['205', '']
  ]);
  const requests = respond(t, url => {
    const id = url.searchParams.get('id');
    if (id) return '<title>' + labels.get(id) + ' - Image View - | Gelbooru</title><img id="image" src="/images/art.png">';
    return [...labels].map(([id, label]) => '<a href="/index.php?page=post&amp;s=view&amp;id=' + id +
      '"><img alt="Rule 34 | ' + label + '" src="/preview/' + id + '.jpg"></a>').join('');
  });
  const expected = ['Gelbooru #201', 'Gelbooru #202', 'night sky, tagme_artist, moon', 'landscape, blue sky', 'Gelbooru #205'];
  const page = await call('feed', manifest.defaultFeed, {page: 1});
  assert.deepEqual(page.items.map(item => item.title), expected);
  const search = await call('search', {keyword: 'tagme'});
  assert.equal(requests.at(-1).searchParams.get('tags'), 'tagme');
  assert.deepEqual(search.items.map(item => item.title), expected);
  for (const item of page.items) assert.equal((await call('detail', item.id)).title, item.title);
  assert.equal((await call('chapter', '201', '_')).pages[0].url, 'https://gelbooru.com/images/art.png');
});

test('Danbooru already keeps general tags out of character and work titles', async t => {
  const {manifest, call} = await loadSource('danbooru.js');
  const row = {id: 301, tag_string_general: 'tagme', file_ext: 'png', file_url: 'https://cdn.donmai.us/demo.png', rating: 'g'};
  respond(t, url => url.pathname === '/posts.json' ? [row] : row);
  const page = await call('feed', manifest.defaultFeed, {page: 1, options: {}});
  assert.equal(page.items[0].title, 'Danbooru 301');
  assert.equal((await call('detail', '301')).title, 'Danbooru 301');
});
