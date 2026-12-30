// Apple 构建元数据与发布说明校验。打包由 tools/package_apple.sh 负责。
import { readFileSync, writeFileSync, mkdirSync, appendFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';

const version = /^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$/m.exec(readFileSync('pubspec.yaml', 'utf8'));
if (!version) throw Error('pubspec.yaml 必须声明应用版本和构建号');
const [, name, number] = version;
function output(key, value) {
  console.log(`${key}=${value}`);
  if (process.env.GITHUB_OUTPUT) appendFileSync(process.env.GITHUB_OUTPUT, `${key}=${value}\n`);
}
const command = process.argv[2];
if (command === 'metadata') {
  const tag = process.env.GITHUB_REF_TYPE === 'tag' ? process.env.GITHUB_REF_NAME : '';
  if (tag && tag !== `v${name}`) throw Error('标签必须与 pubspec.yaml 版本一致');
  output('version', name);
  output('build_number', number);
  output('tag', `v${name}`);
} else if (command === 'plan') {
  const apple = { platform: 'apple', os: 'macos-15', arch: 'universal' };
  let build = true;
  const base = process.env.CHANGE_BASE;
  if (base && !/^0+$/.test(base)) {
    const diff = spawnSync('git', ['diff', '--name-only', base, 'HEAD'], { encoding: 'utf8' });
    if (diff.status !== 0) throw Error('无法确定变动范围');
    const paths = diff.stdout.trim().split(/\r?\n/);
    // 单独更新站点脚本时沿用独立发布流程。
    const inputs = [
      'clients/apple/', 'native/', 'Cargo.toml', 'Cargo.lock', 'assets/', 'LICENSE',
      'docs/licenses/', 'pubspec.yaml', 'tools/platform_build.mjs', 'tools/build_apple_core.py',
      'tools/package_apple.sh', 'tools/release_caches.py', 'tools/apple-polyfills/', 'tools/park-bindgen/', '.github/workflows/',
    ];
    build = paths.some(path => !path.startsWith('assets/sources/') &&
      inputs.some(input => input.endsWith('/') ? path.startsWith(input) : path === input));
  }
  output('build', String(build));
  output('matrix', JSON.stringify({ include: build ? [apple] : [] }));
} else if (command === 'notes') {
  const path = process.argv[3];
  const notes = readFileSync(path, 'utf8').trim();
  const sections = [...notes.matchAll(/^## (.+)$/gm)].map(m => m[1]);
  if (sections.join('|') !== '中文|English') throw Error('发布说明必须只有中文、English 两节');
  const allowed = new Set(['新功能', '改进', '修复', '插件更新', '注意事项', 'New', 'Improvements', 'Fixes', 'Plugin updates', 'Notes']);
  for (const line of notes.split(/\r?\n/)) {
    if (!line.trim() || /^## (中文|English)$/.test(line) || line.startsWith('- ')) continue;
    if (line.startsWith('### ') && allowed.has(line.slice(4))) continue;
    throw Error('发布说明包含不支持的格式');
  }
  const [zh, en] = notes.split('## English');
  if ((zh.match(/^- /gm) ?? []).length !== (en.match(/^- /gm) ?? []).length) throw Error('中英文条目数不一致');
  mkdirSync('test', { recursive: true });
  writeFileSync('test/release-notes.md', `${notes}\n`);
} else throw Error('用法: metadata | plan | notes <path>');
