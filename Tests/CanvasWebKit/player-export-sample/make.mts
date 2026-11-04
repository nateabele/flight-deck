// Writes the player export sample beside this file: the canvas engine's own `exportCheckpoint(id, { player })` of the flow comp the
// canvas player's browser tests use (`Resources/Canvas/browser/player-fixture.ts`), every file of the plan plus its pinned assets.
//
//   node --experimental-strip-types Tests/CanvasWebKit/player-export-sample/make.mts [CANVAS_ROOT]
//
// CANVAS_ROOT is the `Resources/Canvas` folder to build with (default: this repo's). It needs `npm ci` there. Then update the hashes in
// `SHA256SUMS` (`shasum -a 256 $(cat FILES) > SHA256SUMS`), which the iOS tests pin.
import { mkdir, rm, writeFile } from 'node:fs/promises';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const canvas = resolve(process.argv[2] ?? join(here, '../../../Resources/Canvas'));
const { exportFlowComp } = await import(pathToFileURL(join(canvas, 'browser/player-fixture.ts')).href);
const exported: { files: Map<string, Uint8Array | string>; entry: string } = await exportFlowComp();
const out = join(here, 'export');
await rm(out, { recursive: true, force: true });
const names: string[] = [];
for (const [path, body] of [...exported.files].sort(([a], [b]) => a < b ? -1 : 1)) {
  await mkdir(dirname(join(out, path)), { recursive: true });
  await writeFile(join(out, path), body);
  names.push(`export/${path}`);
}
await writeFile(join(here, 'FILES'), names.join('\n') + '\n');
console.log(`wrote ${names.length} files, entry ${exported.entry}`);
