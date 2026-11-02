// What the engine itself costs per commit at 1,000 nodes, built through the real commit path (no shortcut writer), and recovery of the result.
// Usage: node --experimental-strip-types acceptance/engine-cost.ts [events checkpoints nodes]   (200 4 1000 takes about 30 s)
import { CanvasEngine } from '../src/engine/commit.ts';
import { recoverCanvas } from '../src/engine/recovery.ts';
import { hashJson } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { corpusDocument, corpusCommand, percentile } from './corpus.ts';

const shape = { events: Number(process.argv[2] ?? 200), checkpoints: Number(process.argv[3] ?? 4), nodes: Number(process.argv[4] ?? 1000) };
const host = new MemoryCanvasHost(), initial = corpusDocument(shape.nodes);
host.seed(initial);
const genesis = host.bundle.snapshot!;
const options = { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery: 100 };
const engine = await CanvasEngine.open(host, 'canvas-a', options);
const edits: number[] = [], checkpoints: { at: number; ms: number }[] = [];
for (let n = 1; n <= shape.events; n++) {
  const command = corpusCommand(shape, n, engine.state), t = performance.now();
  await engine.submit(command);
  const ms = performance.now() - t;
  if ('kind' in command) checkpoints.push({ at: n, ms: Math.round(ms) }); else edits.push(ms);
}
const full = { lastSeq: host.bundle.lastSeq, snapshot: genesis, events: host.bundle.events }, snapshotted = await host.load('canvas-a', host.lease);
let t = performance.now(); const a = await recoverCanvas(host, 'canvas-a', host.lease, initial, 'session-a', full); const fullMs = performance.now() - t;
t = performance.now(); const b = await recoverCanvas(host, 'canvas-a', host.lease, initial, 'session-a', snapshotted); const snapshotMs = performance.now() - t;
console.log(JSON.stringify({ shape, editCommitMs: { p50: +percentile(edits, .5).toFixed(1), p95: +percentile(edits, .95).toFixed(1) }, checkpointCommitMs: checkpoints,
  fullReplayMs: Math.round(fullMs), pagedWithSnapshotMs: Math.round(snapshotMs), pagesRead: host.pageRequests.length, hashesEqual: hashJson(a.state) === hashJson(b.state) }, null, 2));
