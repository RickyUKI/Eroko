import assert from 'node:assert/strict';
import {copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {after, test} from 'node:test';
import {fileURLToPath} from 'node:url';
import {planIndexes} from '../tools/publish.mjs';

// Use four real plugins and the bundled runtime. Do not read or update any Git refs.
const assets = fileURLToPath(new URL('../assets/', import.meta.url));
const directory = mkdtempSync(path.join(tmpdir(), 'eroko-publication-'));
after(() => rmSync(directory, {recursive: true, force: true}));
const destination = path.join(directory, 'assets');
for (const folder of ['runtime', 'sources']) mkdirSync(path.join(destination, folder), {recursive: true});
const manifest = JSON.parse(readFileSync(path.join(assets, 'sources/index.json'), 'utf8'));
manifest.sources = manifest.sources.filter(row =>
  ['supjav', 'koreanbj_recording', 'yandex', 'catalog-dlsite'].includes(row.key));
writeFileSync(path.join(destination, 'sources/index.json'), JSON.stringify(manifest));
for (const file of ['runtime/park_runtime.js', ...manifest.sources.map(row => 'sources/' + row.file)]) {
  copyFileSync(path.join(assets, file), path.join(destination, file));
}

const first = 'a'.repeat(40);
const second = 'b'.repeat(40);
const raw = 'https://raw.githubusercontent.com/RickyUKI/Eroko/';
const initial = await planIndexes({directory, commit: first});
const previous = () => new Map([...initial].map(([name, data]) => [name, {data: structuredClone(data)}]));
const next = indexes => planIndexes({directory, commit: second, previous: indexes});

test('initial publication covers each plugin exactly once, pinned to main by SHA', () => {
  assert.deepEqual([...initial].map(([name, index]) => [name, index.sources.length]),
    [['sources', 2], ['reverse-search', 1], ['metadata', 1]]);
  for (const index of initial.values()) {
    for (const row of index.sources) {
      assert.equal(row.url, raw + first + '/assets/sources/' + row.key + '.js');
    }
  }
});

test('app-only commit keeps every index byte-for-byte identical', async () => {
  const indexes = await next(previous());
  assert.equal(JSON.stringify([...indexes]), JSON.stringify([...initial]));
});

test('only a changed plugin moves to a newer commit, even within one channel', async () => {
  const old = previous();
  Object.assign(old.get('sources').data.sources[0], {version: '0.0.0', sha256: '0'.repeat(64)});
  const indexes = await next(old);
  const expected = structuredClone(initial);
  const row = expected.get('sources').sources[0];
  row.url = raw + second + '/assets/sources/' + row.key + '.js';
  assert.deepEqual(indexes, expected);
});

test('partial publication, deletion and accidental channel migration are refused', async () => {
  const partial = previous();
  partial.delete('metadata');
  await assert.rejects(next(partial), /缺少部分频道/);
  const old = previous();
  old.get('sources').data.sources.push({...old.get('sources').data.sources[0], key: 'removed'});
  await assert.rejects(next(old), /移除或迁移/);
  const moved = previous();
  moved.get('metadata').data.sources.push(moved.get('sources').data.sources.pop());
  await assert.rejects(next(moved), /移除或迁移/);
});

test('downgrade and digest changes without a version increase are refused', async () => {
  const old = previous();
  old.get('sources').data.sources[0].version = '99.0.0';
  await assert.rejects(next(old), /禁止降版/);
  const modified = previous();
  modified.get('sources').data.sources[0].sha256 = '0'.repeat(64);
  await assert.rejects(next(modified), /同版本/);
});

test('retained pins must point at the exact main repository, commit and file', async () => {
  for (const change of [url => url.replace(first, 'main'), url => url.replace('Eroko/', 'Other/'),
    url => url.replace(/[^/]+\.js$/, 'other.js')]) {
    const old = previous();
    const row = old.get('sources').data.sources[0];
    row.url = change(row.url);
    await assert.rejects(next(old), /下载地址无效/);
  }
});
