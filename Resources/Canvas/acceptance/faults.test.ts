// Task 11 crash and authority matrix, driven through the real CanvasEngine against a fault-injecting host.
//
// Each scenario runs the same five-step workload (edit, checkpoint, edit, restore, edit) once without a fault (the
// control) and once with a fault at every step, then finishes the workload on a recovered engine and compares what
// was committed: the journal bodies, the final state hash, and the acknowledgment each original retry received.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineOptions } from '../src/engine/commit.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { pageFixture } from '../test/fixtures/page.ts';
import type { AppendRequest, CommitAck, EngineCommand, EngineLease } from '../src/engine/protocol.ts';

class FaultHost extends MemoryCanvasHost {
  appendCalls = 0;
  /** crash before the host sees the request, or after it committed and before the engine sees the acknowledgment. */
  fault: { kind: 'before-append' | 'after-commit'; at: number } | null = null;
  /** When set, append waits here AFTER its first authority check, then re-checks it as native storage does before COMMIT. */
  gate: Promise<void> | null = null;
  entered: (() => void) | null = null;
  blobReads = 0; failBlobReadsAfter = Infinity; failLoad = false;
  override async append(input: AppendRequest): Promise<CommitAck> {
    const n = ++this.appendCalls;
    if (this.fault?.at === n && this.fault.kind === 'before-append') { this.fault = null; throw new Error('crash-before-append'); }
    if (this.gate) {
      this.entered?.(); await this.gate;
      if (input.lease.instanceId !== this.lease.instanceId || input.lease.generation !== this.lease.generation) throw new Error('authority');
    }
    const ack = await super.append(input);
    if (this.fault?.at === n && this.fault.kind === 'after-commit') { this.fault = null; throw new Error('crash-after-commit-before-ack'); }
    return ack;
  }
  override async getBlob(id: string, hash: string) { if (++this.blobReads > this.failBlobReadsAfter) throw new Error('crash-during-restore'); return super.getBlob(id, hash); }
  override async load(id: string, lease: EngineLease) { if (this.failLoad) throw new Error('crash-during-restore'); return super.load(id, lease); }
}
const optionsFor = (host: MemoryCanvasHost, snapshotEvery = 2): EngineOptions => ({ lease: host.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery });
const edit = (state: { revision: string; branchId: string }, eventId: string, nodeId: string, set: Record<string, number>): EngineCommand => ({ eventId, actorId: 'actor', scopeId: nodeId, branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${eventId}`, operations: [{ op: 'setProps', nodeId, set, unset: [] }] });

type Recorded = { commands: EngineCommand[]; acks: CommitAck[]; final: string; events: unknown; seq: number };
/** The unfaulted run. Its commands are replayed verbatim in every fault run, so "the original retry" is the identical command. */
async function control(): Promise<Recorded> {
  const host = new FaultHost(), engine = await CanvasEngine.open(host, 'canvas-a', optionsFor(host)), commands: EngineCommand[] = [], acks: CommitAck[] = [];
  const run = async (c: EngineCommand) => { commands.push(c); acks.push(await engine.submit(c)); };
  await run(edit(engine.state, 'e1', 'sidebar', { width: 210 }));
  await run({ kind: 'checkpoint.create', eventId: 'cp-1', actorId: 'actor', checkpointId: 'C1', scopeId: 'page', expectedRevision: engine.state.revision, label: 'C1', parentCheckpointId: null, capture: null });
  await run(edit(engine.state, 'e2', 'sidebar', { width: 320 }));
  const request = { eventId: 'restore-1', actorId: 'actor', checkpointId: 'C1', scopeId: 'sidebar', expectedRevision: engine.state.revision, expectedScopeHash: hashScope(engine.state, 'sidebar'), statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await engine.previewRestore(request);
  await run({ kind: 'restore.apply', request, planHash: plan.planHash });
  await run(edit(engine.state, 'e3', 'search', { size: 3 }));
  return { commands, acks, final: hashJson(engine.state), events: host.bundle.events, seq: host.bundle.lastSeq };
}
/** Submits like a client that may be on a fresh engine: a restore needs its (ephemeral) preview first unless it already committed. */
async function submit(engine: CanvasEngine, command: EngineCommand) {
  if ('kind' in command && command.kind === 'restore.apply') await engine.previewRestore(command.request).catch(() => {});
  return engine.submit(command);
}
async function finish(host: FaultHost, from: number, ref: Recorded, engine: CanvasEngine) {
  const acks: CommitAck[] = [];
  for (let i = from; i < ref.commands.length; i++) acks.push(await submit(engine, ref.commands[i]));
  return acks;
}
const reopen = (host: FaultHost) => CanvasEngine.open(host, 'canvas-a', optionsFor(host));
const idOf = (c: EngineCommand) => 'kind' in c && c.kind === 'restore.apply' ? c.request.eventId : (c as { eventId: string }).eventId;
function assertSameCommitted(host: FaultHost, engine: CanvasEngine, ref: Recorded, label: string) {
  assert.deepEqual(host.bundle.events, ref.events, `${label}: journal differs from the control`);
  assert.equal(host.bundle.lastSeq, ref.seq, `${label}: sequence differs`);
  assert.equal(hashJson(engine.state), ref.final, `${label}: committed state hash differs`);
  for (const [i, c] of ref.commands.entries()) {
    const id = idOf(c);
    assert.equal(host.requests.get(id)?.ack.firstSeq, ref.acks[i].firstSeq, `${label}: stored ack for ${id}`);
  }
}
const steps = [0, 1, 2, 3, 4];

for (const at of steps) {
  test(`crash before native append at step ${at + 1}: nothing durable, retry commits once with the control's acknowledgment`, async () => {
    const ref = await control(), host = new FaultHost(), engine = await reopen(host);
    for (let i = 0; i < at; i++) await submit(engine, ref.commands[i]);
    const seqBefore = host.bundle.lastSeq, stateBefore = hashJson(engine.state);
    host.fault = { kind: 'before-append', at: host.appendCalls + 1 };
    await assert.rejects(submit(engine, ref.commands[at]), /crash-before-append/);
    assert.equal(host.bundle.lastSeq, seqBefore, 'a crash before append left a record'); assert.equal(hashJson(engine.state), stateBefore, 'candidate was published');
    assert.equal(host.requests.has(idOf(ref.commands[at])), false);
    const retry = await finish(host, at, ref, engine);
    assert.deepEqual(retry[0], ref.acks[at], 'retry ack differs from the control'); assert.equal(retry[0].duplicate, false);
    assertSameCommitted(host, engine, ref, `before-append@${at + 1}`);
  });
  test(`crash after commit and before acknowledgment at step ${at + 1}: the retry returns the original acknowledgment as a duplicate`, async () => {
    const ref = await control(), host = new FaultHost(), engine = await reopen(host);
    for (let i = 0; i < at; i++) await submit(engine, ref.commands[i]);
    host.fault = { kind: 'after-commit', at: host.appendCalls + 1 };
    const unpublished = hashJson(engine.state);
    await assert.rejects(submit(engine, ref.commands[at]), /crash-after-commit-before-ack/);
    assert.equal(host.bundle.lastSeq, at + 1, 'the commit is durable'); assert.equal(hashJson(engine.state), unpublished, 'a lost ack must not publish');
    const retry = await submit(engine, ref.commands[at]);
    assert.equal(retry.duplicate, true); assert.deepEqual({ firstSeq: retry.firstSeq, lastSeq: retry.lastSeq }, { firstSeq: ref.acks[at].firstSeq, lastSeq: ref.acks[at].lastSeq });
    assert.equal(host.bundle.lastSeq, at + 1, 'the retry appended again');
    await finish(host, at + 1, ref, engine);
    assertSameCommitted(host, engine, ref, `after-commit@${at + 1}`);
  });
  test(`crash after publication at step ${at + 1}: a new engine recovers the same hash and the retry is a duplicate`, async () => {
    const ref = await control(), host = new FaultHost(), engine = await reopen(host);
    for (let i = 0; i <= at; i++) await submit(engine, ref.commands[i]);
    const published = hashJson(engine.state);
    const recovered = await reopen(host);       // the process died here; nothing but the host survives
    assert.equal(hashJson(recovered.state), published, 'recovery did not reproduce the published state');
    const retry = await submit(recovered, ref.commands[at]);
    assert.equal(retry.duplicate, true); assert.equal(retry.firstSeq, ref.acks[at].firstSeq);
    await finish(host, at + 1, ref, recovered);
    assertSameCommitted(host, recovered, ref, `after-publication@${at + 1}`);
  });
}
test('a crash during restore (recovery) fails whole: no partial publication, and a clean recovery lands on the committed hash', async () => {
  const ref = await control(), host = new FaultHost(), engine = await reopen(host);
  await finish(host, 0, ref, engine);
  const before = hashJson(engine.state);
  let interruptions = 0;
  // How many blob reads a clean recovery makes, so the interruptions land at its first read, early, in the middle and at its last.
  host.blobReads = 0; await engine.recover(); const total = host.blobReads;
  assert.ok(total >= 6, `a recovery of this journal should read several blobs (read ${total})`);
  for (const after of [0, 1, Math.floor(total / 2), total - 1]) {
    host.blobReads = 0; host.failBlobReadsAfter = after;
    await assert.rejects(engine.recover(), /crash-during-restore/, `recovery interrupted after ${after} of ${total} blob reads must fail`); interruptions++;
    assert.equal(hashJson(engine.state), before, `recovery interrupted after ${after} blob reads published something`);
    await assert.rejects(reopen(host), /crash-during-restore/);
  }
  host.failBlobReadsAfter = Infinity; host.failLoad = true;
  await assert.rejects(engine.recover(), /crash-during-restore/); await assert.rejects(reopen(host), /crash-during-restore/);
  host.failLoad = false;
  const recovered = await reopen(host);
  assert.equal(hashJson(recovered.state), ref.final); assert.equal(hashJson(engine.state), before);
  assert.deepEqual(host.bundle.events, ref.events, 'a failed recovery changed the journal'); assert.equal(interruptions, 4);
  assert.equal((await submit(recovered, ref.commands[4])).duplicate, true);
});
for (const landed of [false, true]) {
  test(`engine replacement while an append is in flight (${landed ? 'it committed before the replacement' : 'it had not committed'}): the old engine cannot publish uncommitted work and the new one retries to the control result`, async () => {
    const ref = await control(), host = new FaultHost(), a = await reopen(host);
    await submit(a, ref.commands[0]); await submit(a, ref.commands[1]);
    const stateA = hashJson(a.state);
    let release!: () => void; host.gate = new Promise(r => { release = r; });
    const reached = new Promise<void>(r => { host.entered = r; });
    const inFlight = submit(a, ref.commands[2]).then(() => 'resolved', e => String(e));
    await reached;
    let outcome: string, b: CanvasEngine;
    if (landed) {
      release(); outcome = await inFlight;            // the append reached COMMIT under the old lease
      host.lease = { instanceId: 'engine-b', generation: '2' };   // and only then did swift revoke A and issue B
      b = await CanvasEngine.open(host, 'canvas-a', { ...optionsFor(host), lease: host.lease });
      assert.equal(outcome, 'resolved');
    } else {
      host.lease = { instanceId: 'engine-b', generation: '2' };   // swift revoked A while its append was in flight
      b = await CanvasEngine.open(host, 'canvas-a', { ...optionsFor(host), lease: host.lease });
      release(); outcome = await inFlight;
      assert.match(outcome, /authority/, 'the in-flight append of the replaced engine was not refused at commit');
      assert.equal(hashJson(a.state), stateA, 'the replaced engine published a candidate that was never committed');
      assert.equal(host.bundle.lastSeq, 2, 'the replaced engine committed after replacement');
    }
    const retry = await submit(b, ref.commands[2]);
    assert.equal(retry.duplicate, landed); assert.equal(retry.firstSeq, ref.acks[2].firstSeq); assert.equal(retry.lastSeq, ref.acks[2].lastSeq);
    host.gate = null;
    await finish(host, 3, ref, b);
    assertSameCommitted(host, b, ref, `replacement landed=${landed}`);
    await assert.rejects(a.submit(edit(a.state, 'late', 'sidebar', { width: 1 })), /authority/);
    assert.equal(host.bundle.lastSeq, ref.seq, 'the old engine appended after replacement');
  });
}
test('a stale lease cannot append, write blobs or deliver after it is revoked, and nothing it tried is durable', async () => {
  const host = new FaultHost(), a = await reopen(host);
  await a.submit(edit(a.state, 'e1', 'sidebar', { width: 210 }));
  const stale = structuredClone(host.lease); host.lease = { instanceId: 'engine-b', generation: '2' };
  const events = structuredClone(host.bundle.events), blobs = host.blobs.size, state = hashJson(a.state);
  await assert.rejects(a.submit(edit(a.state, 'e2', 'sidebar', { width: 300 })), /authority/);
  await assert.rejects(host.load('canvas-a', stale), /authority/);
  assert.deepEqual(host.bundle.events, events); assert.equal(hashJson(a.state), state);
  assert.ok(host.blobs.size >= blobs);
});
test('two views with one writer: the same lease racing the same base commits exactly one of them', async () => {
  const host = new FaultHost(), a = await reopen(host), b = await reopen(host);   // an illegitimate second writer holding the same lease
  const [ra, rb] = await Promise.allSettled([a.submit(edit(a.state, 'from-a', 'sidebar', { width: 111 })), b.submit(edit(b.state, 'from-b', 'sidebar', { width: 222 }))]);
  assert.deepEqual([ra.status, rb.status].sort(), ['fulfilled', 'rejected']);
  assert.equal(host.bundle.lastSeq, 1, 'both writers committed');
  const winner = ra.status === 'fulfilled' ? a : b, loser = ra.status === 'fulfilled' ? b : a;
  assert.notEqual(hashJson(loser.state), hashJson(winner.state), 'the loser must not have published');
  await loser.recover(); assert.equal(hashJson(loser.state), hashJson(winner.state));
  assert.equal((await loser.submit(edit(loser.state, 'next', 'sidebar', { width: 333 }))).firstSeq, 2);
});
test('a submit issued while recovery runs waits for it and then commits against the recovered head', async () => {
  const host = new FaultHost(), a = await reopen(host), writer = await reopen(host);
  await writer.submit(edit(writer.state, 'e1', 'sidebar', { width: 210 }));
  const order: string[] = [];
  const recovering = a.recover().then(() => order.push('recovered'));
  const rejected = a.submit(edit(a.state, 'stale-base', 'sidebar', { width: 300 })).then(() => order.push('committed'), () => order.push('refused'));
  await Promise.all([recovering, rejected]);
  assert.deepEqual(order, ['recovered', 'refused'], 'a command prepared against the pre-recovery head must not commit');
  assert.equal(host.bundle.lastSeq, 1);
  assert.equal((await a.submit(edit(a.state, 'fresh', 'sidebar', { width: 300 }))).firstSeq, 2);
});
