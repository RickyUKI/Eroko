import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { pathToFileURL } from 'node:url';

const assets = new URL('../assets/', import.meta.url);
const source = JSON.parse(await readFile(new URL('tag_translations/ehentai/zh-Hans.json', assets), 'utf8'));
const namespaces = new Set(['female', 'male', 'mixed', 'other', 'language', 'location', 'parody', 'reclass']);
const publicTerms = [
  'eldoria', 'shadowfang', 'glade', 'safe haven', 'refuge', 'beast',
  'monster', 'power', 'ability', 'magical forest', 'forest', 'magic',
];
const publicChinese = {
  eldoria: '埃尔多利亚', shadowfang: '暗影獠牙', glade: '林间空地',
  'safe haven': '安全庇护所', refuge: '避难所', beast: '野兽', monster: '怪物',
  power: '力量', ability: '能力', 'magical forest': '魔法森林', forest: '森林', magic: '魔法',
};
const locales = [
  ['zh-Hans', 'zh-CN'],
  ['zh-Hant', 'zh-TW'],
  ['ja', 'ja'],
  ['ko', 'ko'],
  ['en', 'en'],
  ['es', 'es'],
  ['ru', 'ru'],
  ['ar', 'ar'],
];

const seen = new Set();
const terms = Object.entries(source.tags)
  .filter(([key]) => namespaces.has(key.split(':', 1)[0]))
  .map(([key, translation]) => ({
    key: key.slice(key.indexOf(':') + 1),
    title: Object.hasOwn(source.tags, 'parody:' + key.slice(key.indexOf(':') + 1)),
    translation,
  }))
  .filter(({ key, translation }) => key.trim() && translation.trim())
  .concat(publicTerms.map((key) => ({ key, translation: publicChinese[key] ?? key })))
  .filter(({key}) => {
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  })
  .sort((a, b) => b.key.length - a.key.length || a.key.localeCompare(b.key));

async function translateBatch(values, target) {
  const query = values.join('\n');
  const url = new URL('https://translate.google.com/translate_a/single');
  url.search = new URLSearchParams({ client: 'gtx', sl: 'en', tl: target, dt: 't', q: query });
  const response = await fetch(url, {redirect: 'error', signal: AbortSignal.timeout(15000)});
  if (!response.ok) throw new Error(`translation failed: HTTP ${response.status}`);
  const data = await response.json();
  const text = Array.isArray(data) && Array.isArray(data[0])
    ? data[0].map((part) => Array.isArray(part) ? String(part[0] ?? '') : '').join('')
    : '';
  const lines = text.split(/\\n|\r?\n/);
  if (lines.length !== values.length) {
    console.warn(`translation line count mismatch: ${lines.length}/${values.length}`, JSON.stringify(text).slice(0, 240));
    throw new Error(`translation line count mismatch: ${lines.length}/${values.length}`);
  }
  return lines;
}

async function translateAll(values, target) {
  const result = [];
  const batches = [];
  for (let i = 0; i < values.length;) {
    const batch = [];
    let size = 0;
    while (i + batch.length < values.length) {
      const value = values[i + batch.length];
      const next = size === 0 ? value.length : size + 1 + value.length;
      if (batch.length > 0 && next > 480) break;
      batch.push(value);
      size = next;
    }
    batches.push(batch);
    i += batch.length;
  }
  for (let i = 0; i < batches.length; i += 4) {
    const translated = await Promise.all(batches.slice(i, i + 4).map(async (batch) => {
      for (let attempt = 0; attempt < 3; attempt++) {
        try {
          return await translateBatch(batch, target);
        } catch (error) {
          if (attempt === 2) throw error;
          await new Promise((resolve) => setTimeout(resolve, 750 * (attempt + 1)));
        }
      }
      return [];
    }));
    result.push(...translated.flat());
    process.stdout.write(`\r${target}: ${result.length}/${values.length}`);
  }
  process.stdout.write('\n');
  return result;
}

// Titles can be romanized Japanese. Preserve existing translations, and never
// send an unknown title through a translator for English common nouns.
export async function completeTerms(input, previous, locale, target, translate = translateAll) {
  const entries = { ...previous };
  const pending = [];
  for (const {key, translation, title} of input) {
    if (Object.hasOwn(entries, key)) continue;
    if (locale === 'zh-Hans') {
      entries[key] = {translation, aliases: [key, translation]};
    } else if (locale === 'en' || title) {
      entries[key] = {translation: key, aliases: [key]};
    } else {
      pending.push(key);
    }
  }
  if (pending.length) {
    const translated = await translate(pending, target);
    if (translated.length !== pending.length) throw new Error('Translation count mismatch in ' + locale);
    pending.forEach((key, i) => {
      entries[key] = {translation: translated[i].trim(), aliases: [key]};
    });
  }
  for (const {key, title} of input) {
    const value = entries[key]?.translation;
    if (typeof value !== 'string' || !value.trim() || value.length > 256 || /[\x00-\x1f\u007f\ufffd]/u.test(value)) {
      throw new Error('Invalid translation in ' + locale);
    }
    if (!title) continue;
    const verb = locale === 'es' && /\bshit[ae]/i.test(key) && /mierda/i.test(value);
    const pronoun = /\bore\b/i.test(key) && (
      (locale === 'es' && /\bmineral\b/i.test(value)) ||
      (locale === 'zh-Hant' && value.includes('礦石'))
    );
    if (verb || pronoun) {
      throw new Error('Review mistranslated title in ' + locale + ': ' + key);
    }
  }
  return entries;
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const check = process.argv.includes('--check');
  const directory = new URL('worldbook_terms/', assets);
  if (!check) await mkdir(directory, {recursive: true});
  for (const [locale, target] of locales) {
    const path = new URL(locale + '.json', directory);
    let pack;
    try {
      pack = JSON.parse(await readFile(path, 'utf8'));
    } catch (error) {
      if (check || error.code !== 'ENOENT') throw error;
      pack = {
        schema: 2, type: 'worldbook-terms', locale, version: '1.1.0',
        sources: ['EhTagTranslation/Database', 'ses-world/sillytavern-world/Eldoria.json'],
        terms: {},
      };
    }
    if (pack.schema !== 2 || pack.type !== 'worldbook-terms' || pack.locale !== locale ||
        !pack.terms || typeof pack.terms !== 'object' || Array.isArray(pack.terms)) {
      throw new Error('Invalid worldbook pack: ' + locale);
    }
    const incomplete = terms.some(({key}) => !Object.hasOwn(pack.terms, key));
    if (check && incomplete) throw new Error('Missing worldbook entries: ' + locale);
    pack.terms = await completeTerms(terms, pack.terms, locale, target);
    if (!check && incomplete) await writeFile(path, JSON.stringify(pack) + '\n');
  }
  console.log(`${check ? 'checked' : 'generated'} ${terms.length} terms for ${locales.length} locales`);
}
