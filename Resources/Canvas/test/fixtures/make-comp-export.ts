// Writes the checked-in export fixture the WebKit snapshot harness renders: node scripts/... not needed at run time.
//   node --experimental-strip-types test/fixtures/make-comp-export.ts ../../Tests/CanvasWebKit/comp-export-sample
// The pages, checkpoint.json and hashes come from the real engine over the production kit; assets/ is left out because the
// harness copies production/kit.css next to the pages (the same bytes the manifest pins).
import { mkdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { openPinned, rootProps, checkpoint, declaration } from './comp.ts';
const out = process.argv[2];
if (!out) throw new Error('usage: make-comp-export.ts <dir>');
const { engine } = await openPinned();
await engine.submit(rootProps(engine.state, declaration()));
await checkpoint(engine, 'comp-r1');
const plan = await engine.exportCheckpoint('comp-r1');
await mkdir(out, { recursive: true });
for (const { path, html } of plan.html) await writeFile(join(out, path), html);
await writeFile(join(out, 'checkpoint.json'), plan.checkpointJson);
console.log(plan.html.map(p => p.path).join('\n'));
