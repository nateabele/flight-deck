// Fix round 1 (whole-branch review I2, I3): the periodic snapshot must never turn accepted history into a permanent write
// barrier. These drive the production TypeScript engine through the real bridge codec into the real native bridge handler
// and SQLite storage (test/fixtures/native-host.ts), so the native blob (16 MiB) and reference (1,024) bounds are the real ones.
//
// Build the native host first: ./scripts/build-canvas-native-host.sh (scripts/test-canvas-acceptance.sh does).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashJson } from '../src/engine/hash.ts';
import { createDocument } from '../src/engine/model.ts';
import type { DocumentState, EngineCommand } from '../src/engine/protocol.ts';
import { NativeHostProcess, nativeHostAvailable } from '../test/fixtures/native-host.ts';

const skip = nativeHostAvailable ? false : 'native host not built (scripts/build-canvas-native-host.sh)';
const initial = (): DocumentState => createDocument('document-a');
const options = (native: NativeHostProcess) => ({ lease: native.lease, initial: initial(), sessionId: 'session-a' });
const seed = (state: DocumentState): EngineCommand => ({ eventId: 'seed', actorId: 'actor', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision, transactionId: 'tx-seed',
  operations: [{ op: 'insert', parentId: state.rootId, beforeId: null, node: { id: 'note', type: 'text', props: { text: 'x' }, children: [] } }] });
/** A distinct ~`bytes` text edit: well under the 1 MiB command bound, so only accumulated history can be large. */
const textEdit = (state: DocumentState, n: number, bytes: number): EngineCommand => ({ eventId: `edit-${n}`, actorId: 'actor', scopeId: 'note', branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${n}`,
  operations: [{ op: 'text', nodeId: 'note', text: `${n}:`.padEnd(bytes, String.fromCharCode(97 + n % 26)) }] });

test('I3: ~200 KiB edits to sequence 99 do not block edit 100, editing continues past it, and recovery reproduces the state hash', { skip, timeout: 600_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    await engine.submit(seed(engine.state));
    for (let n = 2; n <= 99; n++) await engine.submit(textEdit(engine.state, n, 200 * 1024));
    assert.equal(engine.lastSeq, 99);
    // The 100th append is where the periodic snapshot is due. It must commit.
    const at100 = textEdit(engine.state, 100, 200 * 1024), ack = await engine.submit(at100);
    assert.equal(ack.firstSeq, 100);
    for (let n = 101; n <= 104; n++) await engine.submit(textEdit(engine.state, n, 200 * 1024));
    assert.equal(engine.lastSeq, 104);
    const hash = hashJson(engine.state);
    await native.replaceLease();
    const recovered = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    assert.equal(recovered.lastSeq, 104);
    assert.equal(hashJson(recovered.state), hash);
    // The original retry of the command at the boundary still gets its original acknowledgment.
    assert.deepEqual(await recovered.submit(at100), { firstSeq: 100, lastSeq: 100, duplicate: true });
  } finally { native.close(); }
});

/** `count` leaves under the root, inserted in commands of 100 operations. */
async function seedLeaves(engine: CanvasEngine, count: number) {
  for (let start = 0; start < count; start += 100) {
    const state = engine.state;
    await engine.submit({ eventId: `leaves-${start}`, actorId: 'actor', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-leaves-${start}`,
      operations: Array.from({ length: Math.min(100, count - start) }, (_, i) => ({ op: 'insert' as const, parentId: state.rootId, beforeId: null, node: { id: `leaf-${start + i}`, type: 'text', props: { text: `leaf ${start + i}` }, children: [] } })) });
  }
}
async function rewriteLeaves(engine: CanvasEngine, count: number, tag: string) {
  for (let start = 0; start < count; start += 100) {
    const state = engine.state;
    await engine.submit({ eventId: `${tag}-${start}`, actorId: 'actor', scopeId: state.rootId, branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${tag}-${start}`,
      operations: Array.from({ length: Math.min(100, count - start) }, (_, i) => ({ op: 'text' as const, nodeId: `leaf-${start + i}`, text: `${tag} ${start + i}` })) });
  }
}
const checkpoint = (engine: CanvasEngine, id: string): EngineCommand => ({ kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'actor', checkpointId: id, scopeId: engine.state.rootId, expectedRevision: engine.state.revision, label: id, parentCheckpointId: null, capture: null });

test('I2: two individually legal checkpoints whose combined references exceed 1,024 do not block the commit at sequence 100', { skip, timeout: 600_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    // Record what each append names, to prove every checkpoint blob stays referenced without any one append re-listing history.
    const host = native.host(), named = new Set<string>(); let widest = 0;
    const append = host.append.bind(host);
    host.append = async request => { widest = Math.max(widest, request.blobRefs.length); for (const h of request.blobRefs) named.add(h); return append(request); };
    const engine = await CanvasEngine.open(host, 'canvas-a', options(native));
    await seedLeaves(engine, 600);
    await engine.submit(checkpoint(engine, 'A'));
    await rewriteLeaves(engine, 600, 'second');
    await engine.submit(checkpoint(engine, 'B'));
    const seeded = engine.lastSeq;
    assert.equal(engine.checkpoints.length, 2);
    for (let n = seeded + 1; n < 100; n++) await engine.submit({ eventId: `small-${n}`, actorId: 'actor', scopeId: 'leaf-0', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: `tx-small-${n}`, operations: [{ op: 'text', nodeId: 'leaf-0', text: `small ${n}` }] });
    assert.equal(engine.lastSeq, 99);
    const at100 = await engine.submit({ eventId: 'small-100', actorId: 'actor', scopeId: 'leaf-0', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: 'tx-small-100', operations: [{ op: 'text', nodeId: 'leaf-0', text: 'small 100' }] }).catch(error => { throw new Error(`edit 100 refused with head ${engine.lastSeq}: ${error.message}`); });
    assert.equal(at100.firstSeq, 100);
    await engine.submit({ eventId: 'small-101', actorId: 'actor', scopeId: 'leaf-0', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: 'tx-small-101', operations: [{ op: 'text', nodeId: 'leaf-0', text: 'small 101' }] });
    const hash = hashJson(engine.state);
    await native.replaceLease();
    const recovered = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    assert.equal(recovered.lastSeq, 101); assert.equal(hashJson(recovered.state), hash); assert.equal(recovered.checkpoints.length, 2);
    assert.ok(named.size > 1200, `both checkpoints' blobs were referenced (${named.size})`);
    assert.ok(widest <= 1024, `no single append named more than the bound (${widest})`);
    const current = native.host(); for (const h of named) await current.getBlob('canvas-a', h);
    // The snapshot at 100 exists and is compact (the head state), not the journal.
    assert.equal((await native.stats()).snapshot, 100);
  } finally { native.close(); }
});

test('I2: a single command that genuinely needs more than 1,024 blob references is refused cleanly by TypeScript before anything is written', { skip, timeout: 600_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await CanvasEngine.open(native.host(), 'canvas-a', options(native));
    await seedLeaves(engine, 1100);
    const before = await native.stats(), head = hashJson(engine.state);
    await assert.rejects(engine.submit(checkpoint(engine, 'too-big')), (error: { code?: string; message: string }) => error.code === 'bounds' && /at most 1024/.test(error.message));
    assert.deepEqual(await native.stats(), before, 'nothing reached storage');
    assert.equal(hashJson(engine.state), head);
    // The canvas is not wedged: an ordinary edit still commits.
    await engine.submit({ eventId: 'after', actorId: 'actor', scopeId: 'leaf-0', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: 'tx-after', operations: [{ op: 'text', nodeId: 'leaf-0', text: 'ok' }] });
  } finally { native.close(); }
});
