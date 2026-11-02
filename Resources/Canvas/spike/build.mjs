import { build } from 'esbuild';
import { mkdir, copyFile, rm, readdir, readFile, writeFile } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';
await rm('dist', { recursive: true, force: true });
await mkdir('dist/puppertino', { recursive: true });
execFileSync('tar', ['-xzf', 'spike/vendor/puppertino-71faf544.tar.gz', '-C', 'dist/puppertino']);
await build({ entryPoints: ['spike/engine.ts'], bundle: true, outfile: 'dist/engine.js', target: 'safari17', format: 'iife' });
await build({ entryPoints: ['spike/gallery.ts'], bundle: true, outfile: 'dist/gallery.js', target: 'safari17', format: 'iife', define: { 'process.env.NODE_ENV': '"production"' } });
for (const name of ['engine.html', 'preview.html', 'puppertino.html', 'macvue.html']) await copyFile(`spike/${name}`, `dist/${name}`);
// Stable paths and content hashes let the native resource handler ship an exact allowlist.
async function files(dir) {
  const out = [];
  for (const e of (await readdir(dir, { withFileTypes: true })).sort((a,b) => a.name.localeCompare(b.name))) {
    const path = `${dir}/${e.name}`;
    if (e.isDirectory()) out.push(...await files(path)); else out.push(path);
  }
  return out;
}
const manifest = {};
for (const file of await files('dist')) manifest[file.slice(5)] = createHash('sha256').update(await readFile(file)).digest('hex');
await writeFile('dist/manifest.json', JSON.stringify(manifest, null, 2) + '\n');
