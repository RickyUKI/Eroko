import {execFileSync} from 'node:child_process';
import {readFileSync} from 'node:fs';
import {fileURLToPath} from 'node:url';
import assert from 'node:assert/strict';
import test from 'node:test';
import {completeTerms} from '../tools/build_worldbook_terms.mjs';

test('worldbook generation retains translated titles and aliases and translates only missing common terms', async () => {
  const old = {
    sky: {translation: 'cielo', aliases: ['sky', 'firmamento']},
    demo: {translation: 'El ejemplo', aliases: ['demo', 'ejemplo']},
    legacy: {translation: 'anterior', aliases: ['legacy']},
  };
  const result = await completeTerms([
    {key: 'sky'}, {key: 'demo', title: true},
    {key: 'ore no demo', title: true}, {key: 'river'},
  ], old, 'es', 'es', async (keys, target) => {
    assert.deepEqual(keys, ['river']);
    assert.equal(target, 'es');
    return ['río'];
  });
  assert.deepEqual(result, {...old,
    'ore no demo': {translation: 'ore no demo', aliases: ['ore no demo']},
    river: {translation: 'río', aliases: ['river']},
  });
});

test('worldbook guard rejects corrupted romanized titles without blocking ordinary mineral terms', async () => {
  for (const [key, locale, translation] of [
    ['demo shite', 'es', 'demo mierda'],
    ['shita demo', 'es', 'mierda demo'],
    ['ore no demo', 'es', 'mineral no demo'],
    ['ore no demo', 'zh-Hant', '礦石之例'],
  ]) {
    await assert.rejects(completeTerms([{key, title: true}], {[key]: {translation}}, locale),
      /Review mistranslated title/);
  }
  const existing = {ore: {translation: 'mineral', aliases: ['ore']}};
  assert.deepEqual(await completeTerms([{key: 'ore'}], existing, 'es'), existing);
});

test('all bundled worldbook dictionaries pass offline checks and retain translated trigger aliases', () => {
  const script = fileURLToPath(new URL('../tools/build_worldbook_terms.mjs', import.meta.url));
  execFileSync(process.execPath, [script, '--check']);
  const pack = locale => JSON.parse(readFileSync(new URL('../assets/worldbook_terms/' + locale + '.json', import.meta.url)));
  const es = pack('es'), hant = pack('zh-Hant');
  assert.equal(es.terms['ore monogatari'].translation, 'ore monogatari');
  assert.equal(hant.terms['ore monogatari'].translation, '俺物語!!');
  assert.equal(hant.terms['ore no natsuyasumi'].translation, '我的暑假');
  assert.equal(es.terms.magic.translation, 'magia');
  assert.deepEqual(es.terms.magic.aliases, ['magic']);
  assert.ok(hant.sources.includes('EhTagTranslation/Database'));
});
