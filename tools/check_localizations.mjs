import { readFile, readdir } from 'node:fs/promises';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const languages = ['zh-Hans', 'zh-Hant', 'ja', 'ko', 'en', 'es', 'ru', 'ar'];
const messages = Object.fromEntries(await Promise.all(languages.map(async (language) => [
  language, JSON.parse(await readFile(join(root, 'assets/i18n', `${language}.json`), 'utf8')),
])));
const base = messages['zh-Hans'];
const failures = [];
const placeholders = (value) => [...new Set(value.match(/\{\w+\}/g) ?? [])].sort().join(',');
for (const [language, values] of Object.entries(messages)) {
  for (const key of Object.keys(base)) {
    if (typeof values[key] !== 'string' || !values[key].trim()) {
      failures.push(`${language}: 缺少有效译文 ${JSON.stringify(key)}`);
    } else if (placeholders(base[key]) !== placeholders(values[key])) {
      failures.push(`${language}: 占位符不一致 ${JSON.stringify(key)}`);
    }
  }
  for (const key of Object.keys(values)) {
    if (!Object.hasOwn(base, key)) failures.push(`${language}: 多余键 ${JSON.stringify(key)}`);
  }
}

async function* swiftFiles(folder) {
  for (const entry of await readdir(folder, { withFileTypes: true })) {
    const path = join(folder, entry.name);
    if (entry.isDirectory()) yield* swiftFiles(path);
    else if (entry.name.endsWith('.swift')) yield path;
  }
}
for (const folder of ['clients/apple/App', 'clients/apple/Sources/ParkCore']) {
  for await (const path of swiftFiles(join(root, folder))) {
    const source = await readFile(path, 'utf8');
    for (const match of source.matchAll(/\btr\(\s*"([^"\\$]+)"\s*[,)]/g)) {
      const key = match[1];
      if (!Object.hasOwn(base, key)) failures.push(`${path}：缺少文案 ${JSON.stringify(key)}`);
    }
  }
}

if (failures.length) {
  console.error(failures.join('\n'));
  process.exitCode = 1;
} else {
  console.log(`八语言文案检查通过：主应用 ${Object.keys(base).length} 个键，静态引用与占位符一致。`);
}
