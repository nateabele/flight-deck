// index.mjs: dist/programs.json, which lists each program's files with their true sizes.
import { existsSync, statSync, readFileSync, writeFileSync, readdirSync } from 'node:fs';
import { gzipSync } from 'node:zlib';
const label = { old: 'the old program', new: 'the rebuild' }, all = {};
for (const w of ['old', 'new']) {
  if (!existsSync(`dist/program-${w}.json`)) continue;
  const names = [`program-${w}.json`, `php-${w}.wasm`, ...(w === 'new' ? ['intl.wasm', 'icu.json'] : []).filter(n => existsSync('dist/' + n))];
  if (process.env.GZ) for (const n of names) { const b = readFileSync('dist/' + n); if (b[0] !== 0x1f) writeFileSync('dist/' + n, gzipSync(b, { level: 9 })); }
  all[w] = { label: label[w], worker: `worker-${w}.js`, files: names.map(name => ({ name, bytes: statSync('dist/' + name).size })) };
}
writeFileSync('dist/programs.json', JSON.stringify(all, null, 1) + '\n');
let sum = 0;
for (const n of readdirSync('dist')) { const s = statSync('dist/' + n).size; sum += s; console.log((s / 1e6).toFixed(2).padStart(7), 'MB', n); }
console.log((sum / 1e6).toFixed(2).padStart(7), 'MB in all');
