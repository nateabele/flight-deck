// Task 11 license review, as a test so it is repeated on every build and not remembered: what the runtime bundles contain, what
// licenses those carry, and whether the shipped NOTICES.txt carries their texts.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { build } from 'esbuild';
import { readFile, readdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import { playerModulePlugin } from '../player-bundle.ts';

const root = fileURLToPath(new URL('..', import.meta.url));
const RUNTIME_PACKAGES = new Set(['zod', '@noble/hashes']);

test('the runtime bundles contain exactly the audited packages, all MIT, and the shipped notices carry each license text', async () => {
  // The same entry points and options as build-production.mjs, kept in memory.
  const result = await build({ absWorkingDir: root, plugins: [await playerModulePlugin()], metafile: true, write: false, entryPoints: { shell: `${root}src/shell.ts`, preview: `${root}src/renderer/preview.ts` }, outdir: `${root}production`, bundle: true, format: 'iife', target: 'safari17', minify: true, legalComments: 'inline' });
  const packages = new Set<string>();
  for (const input of Object.keys(result.metafile.inputs)) {
    const match = /(?:^|\/)node_modules\/((?:@[^/]+\/)?[^/]+)\//.exec(input);
    if (match) packages.add(match[1]);
  }
  assert.deepEqual([...packages].sort(), [...RUNTIME_PACKAGES].sort(), `the runtime bundle contains an unreviewed package: ${[...packages]}`);
  const notices = await readFile(`${root}production/NOTICES.txt`, 'utf8');
  for (const name of packages) {
    const pkg = JSON.parse(await readFile(`${root}node_modules/${name}/package.json`, 'utf8'));
    assert.equal(pkg.license, 'MIT', `${name} is ${pkg.license}`);
    const license = await readFile(`${root}node_modules/${name}/LICENSE`, 'utf8');
    assert.ok(notices.includes(license.trim().split('\n')[0]) && notices.includes(`${name}\n`), `NOTICES.txt does not carry the license of ${name}`);
    assert.ok(notices.includes(license.trim()), `NOTICES.txt carries an altered license text for ${name}`);
  }
  // Puppertino's CSS is the third runtime asset: pinned bytes, MIT, and the license text ships.
  const provenance = JSON.parse(await readFile(`${root}third-party/Puppertino/provenance.json`, 'utf8'));
  assert.equal(provenance.license, 'MIT');
  const licenseBytes = await readFile(`${root}third-party/Puppertino/LICENSE`);
  assert.equal(createHash('sha256').update(licenseBytes).digest('hex'), provenance.files.LICENSE.sha256);
  assert.ok(notices.includes(licenseBytes.toString('utf8').trim()), 'NOTICES.txt does not carry the Puppertino license');
  assert.match(notices, /Puppertino CSS, commit 71faf544f9815355d525c77d4af7f1ae32d5ce3c/);
});
test('nothing licensed by Apple, no font and no symbol file ships in the production folder', async () => {
  const files = await readdir(`${root}production`, { recursive: true });
  const forbidden = files.filter(f => /\.(ttf|otf|woff2?|eot|sfsymbols|car)$/i.test(f) || /\bSF[- ]?(Pro|Symbols|Mono)\b/i.test(f));
  assert.deepEqual(forbidden, [], 'a font or symbol file is in the shipped bundle');
  const css = await readFile(`${root}production/kit.css`, 'utf8');
  assert.equal(/@font-face/.test(css), false, 'the kit declares a webfont');
  assert.equal(/url\(\s*['"]?https?:/i.test(css), false, 'the kit reaches for a remote asset');
});
test('the devDependencies that never ship (frameworks used only for comparison, the browser driver) are not runtime inputs', async () => {
  const pkg = JSON.parse(await readFile(`${root}package.json`, 'utf8'));
  assert.deepEqual(Object.keys(pkg.dependencies).sort(), [...RUNTIME_PACKAGES].sort(), 'a new runtime dependency needs a license review');
  const shell = await readFile(`${root}production/shell.js`, 'utf8');
  assert.equal(/@vue|@macvue|playwright/i.test(shell), false, 'a comparison or test package leaked into the shell bundle');
});
