// Offline by default. Only --publish reads or updates remote refs.
import {execFileSync} from 'node:child_process';
import {readFileSync} from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';
import {generateIndexes} from './publish_sources.mjs';
import {isCommit, sha256} from './publish_common.mjs';

const root = fileURLToPath(new URL('../', import.meta.url));
const channels = ['sources', 'reverse-search', 'metadata'];
const repo = 'RickyUKI/Eroko';
const raw = 'https://raw.githubusercontent.com/' + repo;
const branch = name => 'refs/heads/' + name;
const check = (test, reason) => { if (!test) throw new Error(reason); };
const run = (args, input) => execFileSync('git', ['--no-replace-objects', ...args], {
  cwd: root, input, maxBuffer: 8 * 1024 * 1024, stdio: ['pipe', 'pipe', 'inherit'],
});
const git = (args, input) => run(args, input).toString('utf8').trim();

function committedSnapshot() {
  check(git(['branch', '--show-current']) === 'main', '请在 main 发布');
  check(!git(['status', '--porcelain', '--untracked-files=normal']), '请先提交或移走未提交的改动');
  return git(['rev-parse', 'HEAD']);
}

function fetchIndexes(commit) {
  for (const flag of [[], ['--push']]) {
    const url = git(['remote', 'get-url', ...flag, '--all', 'origin']);
    check(['https://github.com/', 'git@github.com:'].some(prefix =>
      url === prefix + repo || url === prefix + repo + '.git'), '请检查 origin 的 fetch 和 push 地址');
  }
  const refs = new Map(git(['ls-remote', '--heads', 'origin']).split('\n').map(line => {
    const [sha, ref] = line.split('\t');
    return [ref, sha];
  }));
  check(refs.get(branch('main')) === commit, '请先将审核后的 main 推送到 origin，并确保本地与远端一致');
  const previous = new Map();
  for (const channel of channels) {
    const parent = refs.get(branch(channel));
    if (!parent) continue;
    check(isCommit(parent), '远端频道提交无效 ' + channel);
    git(['fetch', '--quiet', '--no-tags', 'origin', branch(channel)]);
    // Never replace an unrelated pre-existing branch or drop its other files.
    check(/^100644 blob [0-9a-f]{40}\tindex\.json$/.test(git(['ls-tree', parent])),
      '发布分支必须只包含普通文件 index.json ' + channel);
    const data = JSON.parse(git(['cat-file', 'blob', parent + ':index.json']));
    previous.set(channel, {parent, data});
  }
  return previous;
}

function scriptCommit(row) {
  const pin = typeof row.url === 'string' && row.url.split('/').at(-4);
  check(isCommit(pin) && row.url === raw + '/' + pin + '/assets/sources/' + row.key + '.js',
    '下载地址无效 ' + row.key);
  return pin;
}

export async function planIndexes({directory = root, commit, previous = new Map()}) {
  check(!previous.size || (previous.size === channels.length && channels.every(c => previous.has(c))),
    '远端缺少部分频道，停止发布');
  const inventory = JSON.parse(readFileSync(path.join(directory, 'assets/sources/index.json'), 'utf8'));
  const history = new Map();
  for (const channel of channels) {
    const old = previous.get(channel)?.data;
    if (previous.size) check(Array.isArray(old?.sources) && old.sources.length, '旧频道索引无效 ' + channel);
    history.set(channel, old);
  }
  const indexes = await generateIndexes({root: directory, commit, previous: history});
  const keys = new Set();
  for (const [channel, index] of indexes) {
    const old = history.get(channel);
    check(index.sources.length, '频道为空 ' + channel);
    const prior = new Map(old?.sources.map(row => [row.key, row]));
    for (const row of index.sources) {
      check(!keys.has(row.key), '重复站点 ' + row.key);
      keys.add(row.key);
      check(scriptCommit(row) === commit, '错误的下载路径 ' + row.key);
      const before = prior.get(row.key);
      prior.delete(row.key);
      if (before && before.sha256.toLowerCase() === row.sha256) {
        // Keep each unchanged plugin pinned to its original main commit. An
        // app-only commit must not alter any channel or trigger downloads.
        scriptCommit(before);
        row.url = before.url;
      }
    }
    check(!prior.size, '拒绝自动移除或迁移插件 ' + [...prior.keys()].join(', '));
  }
  check(keys.size === inventory.sources.length, '站点清单覆盖不完整');
  return indexes;
}

function verifyPins(commit, indexes) {
  const ancestors = new Set([commit]);
  for (const index of indexes.values()) {
    for (const row of index.sources) {
      const pin = scriptCommit(row);
      if (!ancestors.has(pin)) {
        git(['merge-base', '--is-ancestor', pin, commit]);
        ancestors.add(pin);
      }
      const filename = 'assets/sources/' + row.key + '.js';
      for (const revision of new Set([commit, pin])) {
        const bytes = run(['cat-file', 'blob', revision + ':' + filename]);
        check(sha256(bytes) === row.sha256, '下载提交与工作副本不一致 ' + row.key);
      }
    }
  }
}

async function main() {
  const args = process.argv.slice(2);
  const publish = args.length === 1 && args[0] === '--publish';
  check(!args.length || publish, '用法 node tools/publish.mjs [--publish]');
  const commit = publish ? committedSnapshot() : '0'.repeat(40);
  const previous = publish ? fetchIndexes(commit) : new Map();
  const indexes = await planIndexes({commit, previous});
  for (const [channel, index] of indexes) console.log(channel, index.sources.length);
  if (!publish) return console.log('离线校验通过，未发布。');
  verifyPins(commit, indexes);
  check(committedSnapshot() === commit, '校验期间工作区发生变化');
  const updates = [];
  for (const [channel, index] of indexes) {
    const parent = previous.get(channel)?.parent;
    const blob = git(['hash-object', '-w', '--stdin'], JSON.stringify(index, null, 2) + '\n');
    const tree = git(['mktree'], '100644 blob ' + blob + '\tindex.json\n');
    if (parent && git(['rev-parse', parent + '^{tree}']) === tree) continue;
    const next = git(['commit-tree', tree, ...(parent ? ['-p', parent] : []),
      '-m', 'Publish ' + channel + ' from ' + commit]);
    updates.push(next + ':' + branch(channel));
  }
  if (!updates.length) return console.log('三个频道均已是最新，无需发布。');
  git(['push', '--atomic', '--no-follow-tags', 'origin', ...updates]);
  console.log('Published', commit);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => {console.error(error.message); process.exitCode = 1;});
}
