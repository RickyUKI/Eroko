// Shared by the Apple client and the Rust plugin runtime.
import { build } from 'esbuild';
import { dirname, resolve } from 'node:path';
import { mkdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

if (!process.argv[2]) throw new Error('Missing output path for park_polyfills.js');
const output = resolve(process.argv[2]);
await mkdir(dirname(output), { recursive: true });
const root = fileURLToPath(new URL('.', import.meta.url));
await build({
  absWorkingDir: root,
  stdin: {
    contents:
      "import URL from 'core-js-pure/actual/url/index.js'; import URLSearchParams from 'core-js-pure/actual/url-search-params/index.js'; import {DOMParser} from 'linkedom/worker'; Object.assign(globalThis,{URL,URLSearchParams,DOMParser});",
    resolveDir: root,
    sourcefile: 'runtime-polyfills.js',
  },
  bundle: true,
  minify: true,
  platform: 'browser',
  format: 'iife',
  outfile: output,
  logLevel: 'warning',
});
