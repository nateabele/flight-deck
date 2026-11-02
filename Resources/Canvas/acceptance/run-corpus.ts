// Measures recovery of the Task 11 corpus through the real CanvasEngine.open path: the journal paged from the host under the genesis
// snapshot, under a snapshot near the head that is NOT sealed (recovery replays the whole journal, checking the snapshot against it, so those
// two times are the same work), and under the same snapshot marked sealed, which is what native reports for a snapshot an authorized, leased
// append wrote: recovery starts from it, folds the journal before it into the digest and reduces only the tail. Usage: node --experimental-strip-types acceptance/run-corpus.ts [nodes events checkpoints]
// Prints one JSON object. Not part of test:engine: at 1,000 nodes / 10,000 events it takes many minutes.
import { CanvasEngine } from '../src/engine/commit.ts';
import { recoverCanvas } from '../src/engine/recovery.ts';
import { hashJson } from '../src/engine/hash.ts';
import { writeCorpus, bundles, corpusDocument, CORPUS } from './corpus.ts';
import type { Shape } from './corpus.ts';

const arg = (i: number, d: number) => Number(process.argv[i] ?? d);
const shape: Shape = { nodes: arg(2, CORPUS.nodes), events: arg(3, CORPUS.events), checkpoints: arg(4, CORPUS.checkpoints) };
const tailEvents = Math.min(100, Math.floor(shape.events / 4)), snapshotAt = shape.events - tailEvents;
const mb = () => Math.round(process.memoryUsage().rss / 1048576);
const log = (m: string) => console.error(`[corpus ${new Date().toISOString()}] ${m} (rss ${mb()} MB)`);
log(`writing ${JSON.stringify(shape)}`);
const w = await writeCorpus(shape, 100, seq => seq === snapshotAt);
log(`written in ${Math.round(w.writeMs)} ms; snapshot at ${snapshotAt}`);
const { full, snapshotTail } = bundles(w);
// Each open below installs the snapshot it is measuring into the host; an engine that records a head snapshot by itself after a full replay would overwrite it.
(w.host as unknown as { recordSnapshot?: unknown }).recordSnapshot = undefined;
const initial = corpusDocument(shape.nodes);
const open = async (snapshot: typeof w.genesis) => {
  w.host.bundle.snapshot = snapshot;
  const t = performance.now(), engine = await CanvasEngine.open(w.host, 'canvas-a', { ...w.options, initial: structuredClone(initial) });
  return { ms: Math.round(performance.now() - t), engine };
};
log('opening: journal paged under the genesis snapshot');
const a = await open(w.genesis);
log(`genesis snapshot ${a.ms} ms`);
log('opening: journal paged under a snapshot near the head');
const b = await open(snapshotTail.snapshot!);
log(`near-head snapshot ${b.ms} ms`);
log('opening: journal paged under the same near-head snapshot, SEALED');
const sealedSnapshot = { ...snapshotTail.snapshot!, sealed: true };
const c = await open(sealedSnapshot);
log(`sealed near-head snapshot ${c.ms} ms to ready (${JSON.stringify(c.engine.recoveryStatus)})`);
const verifiedAt = performance.now(); await c.engine.verified(); const verifiedMs = Math.round(performance.now() - verifiedAt);
log(`its checkpoints verified ${verifiedMs} ms after ready`);
const ra = await recoverCanvas(w.host, 'canvas-a', w.host.lease, structuredClone(initial), 'session-a', structuredClone(full));
const rb = await recoverCanvas(w.host, 'canvas-a', w.host.lease, structuredClone(initial), 'session-a', structuredClone(snapshotTail));
const rc = await recoverCanvas(w.host, 'canvas-a', w.host.lease, structuredClone(initial), 'session-a', structuredClone({ ...snapshotTail, snapshot: sealedSnapshot }));
console.log(JSON.stringify({
  shape, nodeCount: Object.keys(w.state.nodes).length, checkpoints: a.engine.checkpoints.length, lastSeq: a.engine.lastSeq,
  writeMs: Math.round(w.writeMs), tailEvents, genesisSnapshotMs: a.ms, nearHeadSnapshotMs: b.ms, sealedNearHeadSnapshotMs: c.ms, sealedCheckpointsVerifiedAfterReadyMs: verifiedMs, sealedRecoveryTimingsMs: Object.fromEntries(Object.entries(c.engine.recoveryTimings!).map(([k, v]) => [k, Math.round(v)])), sealedRecovery: c.engine.recoveryStatus,
  stateHashFull: hashJson(a.engine.state), stateHashSnapshotTail: hashJson(b.engine.state), stateHashSealed: hashJson(c.engine.state), expected: hashJson(w.state),
  hashesEqual: hashJson(a.engine.state) === hashJson(b.engine.state) && hashJson(a.engine.state) === hashJson(w.state) && hashJson(c.engine.state) === hashJson(w.state),
  requestIndexEqual: JSON.stringify(ra.requests) === JSON.stringify(rb.requests) && JSON.stringify(ra.requests) === JSON.stringify(rc.requests), requestCount: ra.requests.length,
  targetMs: 2000, meetsTarget: Math.max(a.ms, b.ms) < 2000, sealedMeetsTarget: c.ms < 2000, rssMb: mb(), maxRssMb: Math.round(process.resourceUsage().maxRSS / 1024), node: process.version }, null, 2));
