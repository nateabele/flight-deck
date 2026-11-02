// The Task 11 replay corpus: 1,000 nodes, 10,000 journal events, 100 checkpoints.
//
// Why not drive CanvasEngine.submit for 10,000 commits: measured, a 1,000-node commit costs ~80 ms
// (the tree hash and validation are O(nodes) per event) and every checkpoint.create replays the whole
// journal (O(history); 0.7 s at 40 events, 2.8 s at 200, so about 2 min each near 10,000), which puts a
// 10,000-event build at hours. The writer below mirrors the engine's commit step by step with the engine's
// own primitives (reduce, captureCheckpoint, pendingEventSchema, hashJson) but skips the per-commit journal
// replay. It trusts nothing: the product's recoverCanvas validates every event, hash and Merkle edge of what
// it writes, and corpus.test.ts proves it writes byte-for-byte what the engine writes at a size the engine
// can build.
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineOptions } from '../src/engine/commit.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { ENGINE_VERSION } from '../src/engine/protocol.ts';
import type { DocumentState, PreviewNode, Command, CheckpointCommand } from '../src/engine/protocol.ts';
import { hashJson } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { encodeSnapshot } from '../src/engine/recovery.ts';
import { pendingEventSchema, eventEnvelopeSchema, chainDigest } from '../src/engine/events.ts';
import type { EventEnvelope } from '../src/engine/events.ts';
import { originalCommand } from '../src/engine/recovery.ts';
import { captureCheckpoint } from '../src/engine/checkpoints.ts';
import { captureDependencies, emptyDependencies } from '../src/engine/dependencies.ts';

export const CORPUS = { nodes: 1000, events: 10000, checkpoints: 100 } as const;
export type Shape = { nodes: number; events: number; checkpoints: number };
export const CANVAS = 'canvas-a', SESSION = 'session-a';

/** root + 9 sections + (nodes - 10) text leaves. */
export function corpusDocument(nodes: number = CORPUS.nodes): DocumentState {
  const base = createDocument('document-a');
  const sections = 9, leaves = nodes - 1 - sections;
  const map: Record<string, PreviewNode> = { root: { id: 'root', type: 'VStack', props: {}, children: [] } };
  for (let s = 0; s < sections; s++) {
    const id = `section-${s}`; map.root.children.push(id);
    map[id] = { id, type: 'VStack', props: { spacing: 8 }, children: [] };
  }
  for (let i = 0; i < leaves; i++) {
    const id = `leaf-${i}`, parent = map[`section-${i % sections}`];
    parent.children.push(id); map[id] = { id, type: 'text', props: { text: `Row ${i}` }, children: [] };
  }
  return { ...base, nodes: map, tombstones: [] };
}
/** The n-th command of the corpus: a checkpoint of the whole document every `every` events, a one-text edit otherwise. */
export function corpusCommand(shape: Shape, n: number, state: DocumentState): Command | CheckpointCommand {
  const every = Math.floor(shape.events / shape.checkpoints), leaves = shape.nodes - 10;
  if (n % every === 0) return { kind: 'checkpoint.create', eventId: `ev-${n}`, actorId: 'bench', checkpointId: `cp-${n}`, scopeId: 'root', expectedRevision: state.revision, label: `cp-${n}`, parentCheckpointId: null, capture: null };
  const leaf = `leaf-${(n * 7919) % leaves}`;
  return { eventId: `ev-${n}`, actorId: 'bench', scopeId: leaf, branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${n}`, operations: [{ op: 'text', nodeId: leaf, text: `Row ${n}` }] };
}
export type Written = { genesis: NonNullable<MemoryCanvasHost['bundle']['snapshot']>; host: MemoryCanvasHost; initial: DocumentState; state: DocumentState; events: EventEnvelope[]; requests: { requestId: string; requestHash: string; ack: { firstSeq: number; lastSeq: number; duplicate: false } }[]; options: EngineOptions; writeMs: number; snapshotSeqs: number[] };

/** Writes the corpus into a MemoryCanvasHost the way a committed engine would have left it. */
export async function writeCorpus(shape: Shape = CORPUS, snapshotEvery = 100, snapshotAt?: (seq: number) => boolean): Promise<Written> {
  const host = new MemoryCanvasHost(), initial = corpusDocument(shape.nodes);
  host.seed(initial);
  const genesis = host.bundle.snapshot!;
  const identity = { canvasId: CANVAS, sessionId: SESSION };
  const common = (s: DocumentState) => ({ schemaVersion: 1, ...identity, documentId: s.documentId, branchId: s.branchId, baseRevision: s.revision, revision: s.revision });
  const events: EventEnvelope[] = [], requests: Written['requests'] = [], snapshotSeqs: number[] = [];
  let state = initial, digest = hashJson(initial);
  const started = performance.now();
  const wantSnapshot = snapshotAt ?? (seq => seq % snapshotEvery === 0);
  for (let n = 1; n <= shape.events; n++) {
    const command = corpusCommand(shape, n, state);
    let event, blobs: { hash: string; bytes: Uint8Array }[] = [];
    if ('kind' in command) {
      const prepared = captureCheckpoint(state, command.scopeId, { id: command.checkpointId, label: command.label, parentCheckpointId: null, seq: n, dependencies: captureDependencies(state, command.scopeId, emptyDependencies()), interaction: null });
      event = pendingEventSchema.parse({ ...common(state), kind: 'checkpoint.created', eventId: command.eventId, actorId: command.actorId, scopeId: command.scopeId, transactionId: command.eventId, originalIntent: command, payload: prepared.checkpoint });
      blobs = prepared.blobs;
    } else {
      const next = reduce(state, command);
      event = pendingEventSchema.parse({ ...common(state), kind: 'mutation', eventId: command.eventId, actorId: command.actorId, scopeId: command.scopeId, transactionId: command.transactionId, revision: next.revision, payload: command });
      state = next;
    }
    for (const b of blobs) host.blobs.set(b.hash, b.bytes);
    const committed = eventEnvelopeSchema.parse({ ...event, seq: n }) as EventEnvelope;
    const ack = { firstSeq: n, lastSeq: n, duplicate: false as const };
    const record = { requestId: committed.eventId, requestHash: hashJson(originalCommand(committed)), ack };
    events.push(committed); requests.push(record); digest = chainDigest(digest, committed);
    host.bundle.events.push({ seq: n, body: JSON.parse(JSON.stringify(event)) }); host.bundle.lastSeq = n;
    host.requests.set(record.requestId, { hash: record.requestHash, ack });
    if (wantSnapshot(n)) {
      const bytes = encodeSnapshot(identity, n, state, hashJson(state), hashJson(initial), digest);
      const hash = hashBytes(bytes); host.blobs.set(hash, bytes);
      host.bundle.snapshot = { throughSeq: n, ref: { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1, journalDigest: digest } }; snapshotSeqs.push(n);
    }
  }
  return { genesis, host, initial, state, events, requests, options: { lease: host.lease, initial, sessionId: SESSION, snapshotEvery }, writeMs: performance.now() - started, snapshotSeqs };
}
/** The same corpus built by the real engine commit path, for the equivalence check at a size it can afford. */
export async function engineCorpus(shape: Shape, snapshotEvery: number) {
  const host = new MemoryCanvasHost(), initial = corpusDocument(shape.nodes);
  host.seed(initial);
  const options: EngineOptions = { lease: host.lease, initial, sessionId: SESSION, snapshotEvery };
  const engine = await CanvasEngine.open(host, CANVAS, options);
  for (let n = 1; n <= shape.events; n++) await engine.submit(corpusCommand(shape, n, engine.state));
  return { host, engine, options, initial };
}
export const percentile = (xs: number[], p: number) => { const s = [...xs].sort((a, b) => a - b); return s[Math.min(s.length - 1, Math.ceil(p * s.length) - 1)]; };
/** A recovery bundle that carries the whole journal (genesis snapshot), and the header native storage gives: latest snapshot reference, journal paged by the host. */
export function bundles(w: Written) {
  const events = w.host.bundle.events, snap = w.host.bundle.snapshot!;
  return { full: { lastSeq: w.host.bundle.lastSeq, snapshot: w.genesis, events }, snapshotTail: { lastSeq: w.host.bundle.lastSeq, snapshot: snap, events: [] as typeof events } };
}
