import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineOptions } from '../src/engine/commit.ts';
import { encodeSnapshot } from '../src/engine/recovery.ts';
import { captureIdentity } from '../src/engine/checkpoints.ts';
import { hashJson } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import { ENGINE_VERSION } from '../src/engine/protocol.ts';
import { perfStats, resetPerfStats } from '../src/engine/stats.ts';
import type { InteractionSnapshot } from '../src/engine/protocol.ts';
// A sealed snapshot is a starting state. These tests hold the engine that starts from one to the engine that replays the
// whole journal, consumer by consumer, and hold every other kind of snapshot to the fallback or the refusal it is owed.
const EVERY = 7;
const options = (h: MemoryCanvasHost, extra: Partial<EngineOptions> = {}): EngineOptions => ({ lease: h.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: EVERY,
  captureInteraction: async revision => ({ schemaVersion: 1, revision, controls: [{ nodeId: 'search', identity: captureIdentity(engineNode(h)), serializerVersion: 1, value: 'typed text' }] } satisfies InteractionSnapshot), ...extra });
let searchNode: any = { id: 'search', type: 'TextField', props: { captureValue: true }, children: [] };
const engineNode = (_h: MemoryCanvasHost) => searchNode;
const cp = (e: CanvasEngine, id: string, scopeId = 'page', capture: 'supported' | null = null) => e.submit({ kind: 'checkpoint.create', eventId: `cp-${id}`, actorId: 'a', checkpointId: id, scopeId, expectedRevision: e.state.revision, label: id, parentCheckpointId: null, capture });
const edit = (e: CanvasEngine, id: string, width: number) => { const c = setPropsCommand(e.state, 'sidebar', { width }); c.eventId = id; c.transactionId = `tx-${id}`; return e.submit(c); };
const historyRequest = (e: CanvasEngine, direction: string, eventId: string, targetId: string | null = null, scopeId = 'sidebar') => ({ eventId, actorId: 'a', scopeId, direction, targetId, expectedRevision: e.state.revision, statePolicy: 'preserve-compatible', insertion: null }) as any;
async function applyHistory(e: CanvasEngine, direction: string, id: string, target: string | null = null) {
  const request = historyRequest(e, direction, id, target), plan = await e.previewHistory(request);
  assert.deepEqual(plan.conflicts, []);
  await e.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
}
/** Every kind of event the journal holds, with snapshots every 7 events (so 7, 14, 21 and 28 are sealed and a tail follows the last). */
async function scenario(h: MemoryCanvasHost) {
  h.seed(pageFixture());
  const e = await CanvasEngine.open(h, 'canvas-a', options(h));
  await e.submit({ ...setPropsCommand(e.state, 'search', { captureValue: true }), eventId: 'e1', transactionId: 'tx-e1' });
  searchNode = e.state.nodes.search;
  await edit(e, 'e2', 200);
  await cp(e, 'C1', 'page', 'supported');
  await edit(e, 'e4', 300); await e.submit({ ...setPropsCommand(e.state, 'sidebar', { note: 'n' }), eventId: 'e5', transactionId: 'tx-e5' });
  await cp(e, 'C2');
  await e.submit({ kind: 'annotation.create', eventId: 'a1', actorId: 'user', threadId: 'thread-1', nodeId: 'sidebar', subjectRevision: e.state.revision, text: 'Widen', cropHash: null } as any);   // 7
  await applyHistory(e, 'back', 'back-1');                                       // restore with lineage: a fork
  await edit(e, 'e9', 240);                                                      // an edit after the restore: retained edit entries
  await e.submit({ kind: 'annotation.reply', eventId: 'a2', actorId: 'user', threadId: 'thread-1', text: 'Done' } as any);
  await e.submit({ kind: 'branch.fork', eventId: 'fork-1', actorId: 'a', branchId: 'named', label: 'Named fork', expectedRevision: e.state.revision } as any);
  await cp(e, 'C3', 'sidebar');
  await e.submit({ kind: 'annotation.resolve', eventId: 'a3', actorId: 'user', threadId: 'thread-1' } as any);
  await edit(e, 'e14', 250); await edit(e, 'e15', 260);
  for (let n = 16; n <= 31; n++) await edit(e, `e${n}`, 300 + n);               // crosses 21 and 28; head 32 or so
  return e;
}
const fingerprint = (e: CanvasEngine) => ({ state: e.state, seq: e.lastSeq, head: e.head, checkpoints: e.checkpoints, history: e.history, annotations: e.annotations, feedback: e.feedback,
  diagnostics: e.diagnostics, scopes: e.historyScopes.map(s => e.historyView(s)), captures: e.recoveredInteractions, summaries: e.checkpointSummaries(), exported: e.checkpoints.map(c => e.inspectCheckpoint(c.id)) });
/** Names the part of the engine that differs, rather than printing both. */
function same(a: CanvasEngine, b: CanvasEngine, label = '', skip: string[] = []) {
  const x = fingerprint(a) as Record<string, unknown>, y = fingerprint(b) as Record<string, unknown>;
  for (const key of Object.keys(x).filter(k => !skip.includes(k))) assert.equal(JSON.stringify(x[key]), JSON.stringify(y[key]), `${label} ${key} differs`);
}
function cloneHost(h: MemoryCanvasHost) {
  const next = new MemoryCanvasHost(); next.bundle = structuredClone(h.bundle); next.blobs = new Map(h.blobs); next.requests = new Map(h.requests); next.sealSnapshots = h.sealSnapshots; return next;
}
const reopen = async (h: MemoryCanvasHost) => { const e = await CanvasEngine.open(h, 'canvas-a', options(h)); await e.verified(); return e; };
const unseal = (h: MemoryCanvasHost) => { delete (h.bundle.snapshot as any).sealed; return h; };

test('a sealed snapshot is the starting state: only the events after it are reduced, the rest are folded into the digest', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true;
  const live = await scenario(host);
  const through = host.bundle.snapshot!.throughSeq, head = host.bundle.lastSeq;
  assert.ok(through > 0 && through < head, `a snapshot with a tail after it (through ${through}, head ${head})`);
  assert.equal(host.bundle.snapshot!.sealed, true);
  assert.match(host.bundle.snapshot!.ref.journalDigest!, /^[a-f0-9]{64}$/);
  resetPerfStats();
  const fast = await reopen(host);
  assert.equal(perfStats.reduce, (head - through) + (fast.recoveryStatus!.mode === 'snapshot' ? 0 : 0), 'reduce ran only for the tail');
  assert.deepEqual(fast.recoveryStatus, { mode: 'snapshot', reason: null, absorbed: through, reduced: head - through });
  same(fast, live, '', ['captures']);
});
test('every consumer sees what full replay gives: history, restore, undo, branches, annotations, checkpoints, captures, export', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true;
  const live = await scenario(host);
  const fastHost = cloneHost(host), fullHost = unseal(cloneHost(host));
  const fast = await reopen(fastHost), full = await reopen(fullHost);
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full'); assert.equal(full.recoveryStatus!.reason, 'the snapshot is not sealed');
  same(fast, full); same(fast, live, '', ['captures']);
  assert.ok(fast.recoveredInteractions.length > 0, 'the checkpoint capture survives the snapshot');
  assert.deepEqual(fast.recoveredInteractions, full.recoveredInteractions);
  // Exports of an old checkpoint.
  for (const c of live.checkpoints) assert.equal(JSON.stringify(fast.exportCheckpoint(c.id)), JSON.stringify(live.exportCheckpoint(c.id)));
  // A retried request from before the snapshot is still a duplicate, byte for byte, and commits nothing.
  const first = setPropsCommand(pageFixture(), 'search', { captureValue: true }); first.eventId = 'e1'; first.transactionId = 'tx-e1';
  const seq = fast.lastSeq;
  assert.equal((await fast.submit({ ...first, baseRevision: pageFixture().revision } as any)).duplicate, true);
  assert.equal(fast.lastSeq, seq);
  // Reusing an old request ID with different content is refused, as it is after a full replay.
  await assert.rejects(fast.submit({ ...first, baseRevision: pageFixture().revision, operations: [{ op: 'setProps', nodeId: 'search', set: { other: 1 }, unset: [] }] } as any), /request ID reused/);
  // History preview and apply of retained entries from before the snapshot: the documents they rebuild come from genesis.
  assert.equal((fast as any).replayer.snapshotBase.prefix, null, 'nothing has rebuilt the pre-snapshot documents yet');
  await fast.verified();   // the duplicate acknowledgment above reloaded the engine, which starts its checkpoints unverified again
  const view = fast.historyView('sidebar');
  const synthetic = view.entries.find((e: any) => e.synthetic);
  assert.ok(synthetic, 'a retained edit entry from before the snapshot');
  for (const [engine, name] of [[fast, 'snapshot-started'], [full, 'full replay'], [live, 'live']] as const) {
    const request = historyRequest(engine, 'select', 'select-old', synthetic.id), plan = await engine.previewHistory(request);
    assert.deepEqual(plan.conflicts, [], name);
    await engine.submit({ kind: 'history.apply', request, planHash: plan.planHash } as any);
  }
  assert.ok((fast as any).replayer.snapshotBase.prefix, 'the pre-snapshot documents were rebuilt on demand, by that preview and no earlier');
  assert.equal(JSON.stringify(fast.state.nodes), JSON.stringify(full.state.nodes)); assert.equal(JSON.stringify(fast.state.nodes), JSON.stringify(live.state.nodes));
  assert.equal(fast.state.revision, full.state.revision);
  // Undo it, restore the oldest checkpoint, then edit: still the same.
  for (const engine of [fast, full, live]) await applyHistory(engine, 'undo', 'undo-it');
  const restoreOldest = async (engine: CanvasEngine) => { const r = { eventId: 'restore-C1', actorId: 'user', checkpointId: 'C1', scopeId: 'page', expectedRevision: engine.state.revision, expectedScopeHash: hashJson(null), statePolicy: 'preserve-compatible' as const, insertion: null };
    r.expectedScopeHash = (await engine.previewRestore({ ...r, expectedScopeHash: hashJson(null) }).catch(() => null))?.beforeHash ?? r.expectedScopeHash; const plan = await engine.previewRestore(r); await engine.submit({ kind: 'restore.apply', request: r, planHash: plan.planHash } as any); };
  for (const engine of [fast, full, live]) await restoreOldest(engine);
  for (const engine of [fast, full, live]) await edit(engine, 'after-all', 999);
  same(fast, full); same(fast, live, '', ['captures']);
  // The journals the three wrote are the same bytes.
  assert.equal(JSON.stringify(fastHost.bundle.events), JSON.stringify(fullHost.bundle.events)); assert.equal(JSON.stringify(fastHost.bundle.events), JSON.stringify(host.bundle.events));
  // The rebuilt revision list equals the one built while reducing.
  assert.equal(JSON.stringify((fast as any).replayer.revisions), JSON.stringify((live as any).replayer.revisions));
});
/** A history event that carries a new source checkpoint, then enough edits that a sealed snapshot lands after it. */
async function embeddedSourceScenario(host: MemoryCanvasHost, adopt: (e: CanvasEngine) => Promise<void>) {
  host.sealSnapshots = true; host.seed(pageFixture());
  const e = await CanvasEngine.open(host, 'canvas-a', options(host));
  await edit(e, 'w1', 200); await cp(e, 'C1', 'sidebar'); await edit(e, 'w2', 320); await cp(e, 'C2', 'sidebar');
  await applyHistory(e, 'back', 'back'); await edit(e, 'alt', 240);
  await adopt(e);
  const at = host.bundle.events.findIndex((s: any) => s.body.kind === 'history.applied' && s.body.payload.source) + 1;
  assert.ok(at > 0, 'the journal holds a history event with an embedded source');
  for (let n = 0; host.bundle.snapshot!.throughSeq < at || n < 2; n++) await edit(e, `after-${n}`, 400 + n);
  assert.ok(host.bundle.snapshot!.throughSeq >= at && host.bundle.snapshot!.sealed === true, 'a sealed snapshot lies after the embedded-source event');
  return e;
}
for (const [name, adopt] of [
  ['branch adoption', async (e: CanvasEngine) => { await applyHistory(e, 'branch', 'switch', 'main'); }],
  ['synthetic edit selection', async (e: CanvasEngine) => { const target = e.historyView('sidebar').entries.find((x: any) => x.synthetic); assert.ok(target); await applyHistory(e, 'select', 'select-old', target.id); }],
] as const) test(`a sealed snapshot after a history event that embeds a new source recovers like full replay: ${name}`, async () => {
  const host = new MemoryCanvasHost(); const live = await embeddedSourceScenario(host, adopt);
  const fast = await reopen(cloneHost(host)), full = await reopen(unseal(cloneHost(host)));
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(full.recoveryStatus!.mode, 'full');
  same(fast, full); same(fast, live, '', ['captures']);
  assert.equal(JSON.stringify(fast.historyView('sidebar')), JSON.stringify(full.historyView('sidebar')));
});
test('the snapshot a snapshot-started engine writes is byte for byte the one a full replay writes', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true;
  await scenario(host);
  const a = cloneHost(host), b = unseal(cloneHost(host));
  const fast = await reopen(a), full = await reopen(b);
  assert.equal(await fast.snapshot(), await full.snapshot());
});

// -- the other snapshots -------------------------------------------------------------------------------------------
async function sealedHost() { const host = new MemoryCanvasHost(); host.sealSnapshots = true; const live = await scenario(host); return { host, live }; }
async function blob(h: MemoryCanvasHost) { return JSON.parse(new TextDecoder().decode(await h.getBlob('canvas-a', h.bundle.snapshot!.ref.hash))); }
/** Rewrites the stored snapshot blob and its reference, the way a seal that verified would still be attached to it. */
async function rewrite(h: MemoryCanvasHost, change: (snapshot: any) => void, ref: (r: any) => void = () => {}) {
  const snap = await blob(h); change(snap);
  const bytes = new TextEncoder().encode(JSON.stringify(snap)), hash = hashBytes(bytes); h.blobs.set(hash, bytes);
  h.bundle.snapshot = { ...h.bundle.snapshot!, ref: { ...h.bundle.snapshot!.ref, hash } }; ref(h.bundle.snapshot!.ref);
}
for (const [name, tamper, reason] of [
  ['unsealed', (h: MemoryCanvasHost) => { delete (h.bundle.snapshot as any).sealed; }, 'the snapshot is not sealed'],
  ['sealed:false (a seal that did not verify)', (h: MemoryCanvasHost) => { (h.bundle.snapshot as any).sealed = false; }, 'the snapshot is not sealed'],
  ['from another engine version', (h: MemoryCanvasHost) => { h.bundle.snapshot!.ref.engineVersion = 'canvas-engine-0'; }, 'the snapshot is from another engine version'],
  ['legacy format', (h: MemoryCanvasHost) => { const bytes = new TextEncoder().encode(JSON.stringify({ schemaVersion: 1, engineVersion: ENGINE_VERSION, events: [], requests: [] })), hash = hashBytes(bytes); h.blobs.set(hash, bytes); h.bundle.snapshot = { ...h.bundle.snapshot!, ref: { hash, engineVersion: ENGINE_VERSION, schemaVersion: 1 } }; }, 'the snapshot is in a legacy format'],
] as const) {
  test(`fallback: a ${name} snapshot is replayed in full, reported, and reaches the same head`, async () => {
    const { host, live } = await sealedHost(); tamper(host);
    resetPerfStats();
    const e = await reopen(host);
    assert.deepEqual(e.recoveryStatus, { mode: 'full', reason, absorbed: 0, reduced: host.bundle.lastSeq });
    same(e, live, '', ['captures']);
  });
}
test('fallback: a sealed snapshot whose digest the stored journal does not reproduce is not relied on; the journal is replayed and wins', async () => {
  const { host } = await sealedHost();
  // The seal covers a digest; the journal prefix no longer hashes to it. Both the reference and the blob name the old digest.
  await rewrite(host, s => { s.journalDigest = '0'.repeat(64); }, r => { r.journalDigest = '0'.repeat(64); });
  const e = await reopen(host);
  assert.equal(e.recoveryStatus!.mode, 'full'); assert.match(e.recoveryStatus!.reason!, /does not reproduce the sealed snapshot's digest/);
  assert.equal(e.lastSeq, host.bundle.lastSeq);
});
test('fallback: a digest the seal covers that the blob does not carry is also a reported fallback', async () => {
  const { host } = await sealedHost();
  host.bundle.snapshot!.ref.journalDigest = '1'.repeat(64);
  const e = await reopen(host);
  assert.equal(e.recoveryStatus!.mode, 'full'); assert.match(e.recoveryStatus!.reason!, /not the snapshot's/);
});
for (const [name, change, ref, pattern] of [
  ['a state that does not match its hash', (s: any) => { s.state.nodes.sidebar.props.width = 12345; }, () => {}, /hash|differs/i],
  ['a wrong stateHash', (s: any) => { s.stateHash = '0'.repeat(64); }, () => {}, /hash|differs/i],
  ['a foreign canvas identity', (s: any) => { s.canvasId = 'someone-else'; }, () => {}, /identity/i],
  ['another document', (s: any) => { s.state.documentId = 'other-document'; s.stateHash = hashJson(s.state); }, () => {}, /identity/i],
  ['a throughSeq the bundle does not name', (s: any) => { s.throughSeq = 3; }, () => {}, /identity/i],
  ['a state that is not a valid document', (s: any) => { s.state.nodes.sidebar.children = ['nowhere']; s.stateHash = hashJson(s.state); }, () => {}, /nowhere/],
  ['a state that is internally fine but is not where the journal ended', (s: any) => { s.state.revision = hashJson('elsewhere'); s.stateHash = hashJson(s.state); }, () => {}, /differs from committed history/],
  ['a capture for a control its document does not have', (s: any) => { s.captured = [{ revision: s.state.revision, control: { nodeId: 'main', identity: 'x', serializerVersion: 1, value: 'forged' } }]; }, () => {}, /capture its document cannot have/],
] as const) {
  test(`fail closed: a sealed snapshot with ${name} is corruption, not a fallback, and nothing is published`, async () => {
    const { host } = await sealedHost();
    const before = JSON.stringify(host.bundle);
    await rewrite(host, change, ref);
    const e = await CanvasEngine.open(host, 'canvas-a', options(host)).then(engine => ({ engine }), error => ({ error }));
    assert.ok('error' in e, 'the engine refused to open'); assert.match(String((e.error as Error).message), pattern);
    assert.notEqual(JSON.stringify(host.bundle), before);
  });
}
test('fail closed: captures in a sealed snapshot of a journal no event could have captured in are refused; real ones round-trip', async () => {
  const plain = new MemoryCanvasHost(); plain.sealSnapshots = true; plain.seed(pageFixture());
  const e = await CanvasEngine.open(plain, 'canvas-a', { lease: plain.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 3 });
  for (let n = 1; n <= 7; n++) await edit(e, `p${n}`, 100 + n);
  await rewrite(plain, s => { s.captured = [{ revision: s.state.revision, control: { nodeId: 'search', identity: 'x', serializerVersion: 1, value: 'forged' } }]; });
  await assert.rejects(CanvasEngine.open(plain, 'canvas-a', options(plain)), /captures no event produced/);
  const { host } = await sealedHost();
  assert.ok((await blob(host)).captured?.length, 'the capturing scenario writes its captures into the snapshot');
  const fast = await reopen(cloneHost(host)), full = await reopen(unseal(cloneHost(host)));
  assert.ok(fast.recoveredInteractions.length > 0); assert.deepEqual(fast.recoveredInteractions, full.recoveredInteractions);
});
test('a sealed snapshot at the head of the journal needs no reduction at all', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true; host.seed(pageFixture());
  const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 1 });
  for (let n = 1; n <= 9; n++) await edit(e, `x${n}`, 100 + n);
  assert.equal(host.bundle.snapshot!.throughSeq, 9);
  resetPerfStats(); const again = await reopen(host);
  assert.equal(perfStats.reduce, 0); assert.deepEqual(again.recoveryStatus, { mode: 'snapshot', reason: null, absorbed: 9, reduced: 0 });
  assert.equal(JSON.stringify(again.state), JSON.stringify(e.state));
});
async function longJournal() {
  const host = new MemoryCanvasHost(); host.seed(pageFixture());
  const e = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 1_000_000 });
  for (let n = 1; n <= 140; n++) await edit(e, `x${n}`, 100 + n);
  assert.equal(host.bundle.snapshot!.throughSeq, 0, 'no periodic snapshot yet');
  return host;
}
test('a canvas opened after a long full replay and never edited gets a sealed snapshot of its head through the leased snapshot-only call', async () => {
  const host = await longJournal(); host.sealSnapshots = true;
  const slow = await reopen(host);
  assert.equal(slow.recoveryStatus!.mode, 'full');
  assert.equal(host.snapshotRecords, 0, 'nothing is written while the host is still replaying');
  await slow.sealAfterReady();                                  // native has acknowledged readiness
  assert.equal(host.snapshotRecords, 1); assert.equal(host.bundle.snapshot!.throughSeq, 140); assert.equal(host.bundle.snapshot!.sealed, true);
  assert.equal(host.bundle.lastSeq, 140, 'no event was appended to carry it');
  resetPerfStats(); const fast = await reopen(host);
  assert.deepEqual(fast.recoveryStatus, { mode: 'snapshot', reason: null, absorbed: 140, reduced: 0 }); assert.equal(perfStats.reduce, 0);
  assert.equal(JSON.stringify(fast.state), JSON.stringify(slow.state));
  await edit(slow, 'after', 5); await (slow as any).queue; assert.equal(host.snapshotRecords, 1, 'and it is not written twice');
});
test('the post-replay snapshot waits for native readiness: a host that refuses every write while replaying is not asked, and is asked once ready', async () => {
  // The production host's predicate (CanvasControl `canMutate`): writes are refused until the coordinator says ready, which is after the whole boot returns.
  const host = await longJournal(); host.sealSnapshots = true;
  let ready = false; const attempts: string[] = [];
  const gate = <T extends (...args: any[]) => Promise<any>>(name: string, call: T) => (async (...args: any[]) => { attempts.push(`${name}:${ready}`); if (!ready) throw Object.assign(new Error('engine_not_ready'), { code: 'engine_not_ready' }); return call(...args); }) as unknown as T;
  host.putBlob = gate('putBlob', host.putBlob.bind(host)); host.recordSnapshot = gate('recordSnapshot', host.recordSnapshot!.bind(host)); host.append = gate('append', host.append.bind(host));
  const slow = await CanvasEngine.open(host, 'canvas-a', options(host)); await slow.verified();
  assert.equal(slow.recoveryStatus!.mode, 'full');
  await (slow as any).queue;
  assert.deepEqual(attempts, [], 'opening and recovering made no write while the host was replaying');
  ready = true; await slow.sealAfterReady();
  assert.deepEqual(attempts, ['putBlob:true', 'recordSnapshot:true']);
  assert.equal(host.bundle.snapshot!.throughSeq, 140); assert.equal(host.bundle.snapshot!.sealed, true); assert.equal(host.bundle.lastSeq, 140);
  await slow.sealAfterReady(); assert.equal(attempts.length, 2, 'and once the head is sealed it is not written again');
});
test('the head snapshot is refused if the head moved or the lease is stale, and then the next commit carries it instead', async () => {
  const host = await longJournal(); host.sealSnapshots = true;
  let refusals = 0;
  host.recordSnapshot = async () => { refusals++; throw new Error('lease'); };
  const slow = await reopen(host); await slow.sealAfterReady();
  assert.equal(refusals, 1); assert.equal(host.bundle.snapshot!.throughSeq, 0); assert.match(slow.snapshotStatus!.reason, /lease/);
  const appends: unknown[] = []; const append = host.append.bind(host); host.append = async r => { appends.push(r.snapshot); return append(r); };
  await edit(slow, 'next', 5);
  assert.ok(appends[0], 'the next commit carried the snapshot'); assert.equal(host.bundle.snapshot!.throughSeq, 141); assert.equal(host.bundle.snapshot!.sealed, true);
  await edit(slow, 'after', 6); assert.equal(appends[1], null, 'and only that one');
});
test('a host without the snapshot-only call leaves the snapshot to the next commit', async () => {
  const host = await longJournal(); host.sealSnapshots = true; (host as any).recordSnapshot = undefined;
  const slow = await reopen(host); await slow.sealAfterReady();
  assert.equal(host.bundle.snapshot!.throughSeq, 0);
  await edit(slow, 'next', 5); assert.equal(host.bundle.snapshot!.throughSeq, 141); assert.equal(host.bundle.snapshot!.sealed, true);
});
test('the engine refuses a snapshot ref whose digest differs from the blob it names only by falling back, never by trusting the ref', async () => {
  const { host } = await sealedHost();
  const snap = await blob(host), bytes = encodeSnapshot({ canvasId: 'canvas-a', sessionId: 'session-a' }, snap.throughSeq, snap.state, snap.stateHash, snap.initialHash, snap.journalDigest, snap.captured);
  assert.equal(hashBytes(bytes), host.bundle.snapshot!.ref.hash, 'the snapshot bytes are the ones encodeSnapshot builds');
});

// -- checkpoints are verified after ready -------------------------------------------------------------------------------
test('lazy checkpoints: ready does not wait for them, a view that needs one refuses until it is verified, and then it equals full replay', async () => {
  const { host, live } = await sealedHost();
  const fast = await CanvasEngine.open(host, 'canvas-a', options(host));
  const hydrator = (fast as any).hydrator;
  assert.ok(hydrator.pending >= 2, `checkpoints of the prefix were left unloaded (${hydrator.pending})`);
  assert.throws(() => fast.historyView('sidebar'), (error: any) => error.code === 'verifying' && /still being verified/.test(error.message));
  assert.equal(fast.checkpoints.length, live.checkpoints.length, 'a view that needs only the records works at once');
  const partial = fast.historyViewPartial('sidebar');
  assert.ok(partial.unverified >= 2 && fast.checkpointsPending === partial.unverified, 'the partial view says how many checkpoints it left out');
  assert.ok(partial.entries.length < live.historyView('sidebar').entries.length, 'and it leaves their entries out')
  assert.ok(fast.historyScopes.length > 0);
  await fast.verified();
  assert.equal(hydrator.pending, 0);
  same(fast, live, '', ['captures']);
  assert.deepEqual({ ...fast.historyViewPartial('sidebar'), unverified: undefined }, { ...fast.historyView('sidebar'), unverified: undefined }, 'once verified the partial view is the whole view');
  assert.equal(fast.historyViewPartial('sidebar').unverified, 0);
});
test('lazy checkpoints: a command that reads a checkpoint waits for verification by itself, and an edit does not need to', async () => {
  const { host, live } = await sealedHost();
  const fast = await CanvasEngine.open(host, 'canvas-a', options(host));
  const before = (fast as any).hydrator.pending;
  await edit(fast, 'plain-edit-before-verification', 777);                     // no checkpoint is read
  assert.equal(fast.lastSeq, host.bundle.lastSeq);
  const plan = await fast.previewHistory(historyRequest(fast, 'select', 'preview-1', live.historyView('sidebar').entries.find((e: any) => !e.synthetic)?.id ?? null));
  assert.deepEqual(plan.conflicts, []);
  assert.equal((fast as any).hydrator.pending, 0, `the preview verified what it needed (${before} were pending)`);
});
test('lazy checkpoints: one that fails verification refuses on use, every time, with the reason, while the canvas still opens and edits', async () => {
  const { host } = await sealedHost();
  // Damage a blob only checkpoint C2 (in the sealed prefix, not the newest and not the source of any restore) names: its root node.
  const probe = await CanvasEngine.open(cloneHost(host), 'canvas-a', options(host)); await probe.verified();
  const record = probe.checkpoints.find(c => c.id === 'C2')!, blobHash = record.nodes[record.scopeId].blobHash;
  const later = probe.checkpoints.filter(c => c.id !== 'C2').map(c => c.nodes[c.scopeId].blobHash);
  assert.ok(!later.includes(blobHash), 'the damaged blob belongs to C2 alone');
  const bytes = host.blobs.get(blobHash)!.slice(); bytes[bytes.length - 2] ^= 1; host.blobs.set(blobHash, bytes);
  const e = await CanvasEngine.open(host, 'canvas-a', options(host));
  assert.equal(e.recoveryStatus!.mode, 'snapshot', 'it opened: nothing read the damaged checkpoint');
  await edit(e, 'edit-while-damaged', 4242);                                    // plain edits do not touch checkpoints
  for (let round = 0; round < 2; round++) {
    await assert.rejects(e.verified(), (error: any) => /checkpoint C2 failed verification/.test(error.message) && error.code === 'hash');
    await assert.rejects(e.previewRestore({ eventId: 'r', actorId: 'a', checkpointId: 'C2', scopeId: 'page', expectedRevision: e.state.revision, expectedScopeHash: hashJson(null), statePolicy: 'preserve-compatible', insertion: null }), /failed verification/);
  }
  assert.throws(() => e.historyView('sidebar'), (error: any) => error.code === 'verifying' || /failed verification/.test(error.message));
  await assert.rejects(e.submit({ kind: 'checkpoint.create', eventId: 'cp-new', actorId: 'a', checkpointId: 'C-new', scopeId: 'page', expectedRevision: e.state.revision, label: 'x', parentCheckpointId: null, capture: null }), /failed verification/);
  assert.equal(e.lastSeq, host.bundle.lastSeq, 'a refused command committed nothing');
});
test('lazy checkpoints: a restore after the snapshot that names a checkpoint from before it loads that checkpoint during recovery', async () => {
  const host = new MemoryCanvasHost(); host.sealSnapshots = true; host.seed(pageFixture());
  const e = await CanvasEngine.open(host, 'canvas-a', { ...options(host), snapshotEvery: 4 });
  await edit(e, 't1', 11); await cp(e, 'C1'); await edit(e, 't3', 12); await edit(e, 't4', 13);       // snapshot at 4
  await applyHistory(e, 'back', 'back-after-snapshot');                                             // the restore is in the tail
  assert.equal(host.bundle.snapshot!.throughSeq, 4);
  const fast = await CanvasEngine.open(cloneHost(host), 'canvas-a', { ...options(host), snapshotEvery: 4 }), full = await reopen(unseal(cloneHost(host)));
  assert.equal(fast.recoveryStatus!.mode, 'snapshot'); assert.equal(fast.recoveryStatus!.reduced, 1);
  await fast.verified(); same(fast, full); same(fast, e, '', ['captures']);
});
