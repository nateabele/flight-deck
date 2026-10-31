import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineCommand, Json } from '../src/engine/protocol.ts';
import { StreamRegistry, StreamSession, engineBind } from '../src/stream/producer.ts';
import type { StreamHost, RecordResult } from '../src/stream/producer.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';

const bytes = (text: string) => new TextEncoder().encode(text);
const rec = (id: string, text: string, to = 'page') => JSON.stringify({ id, ops: [{ op: 'add', to, id: `n-${id}`, type: 'text', props: { text } }] });
async function harness() {
  const host = new MemoryCanvasHost(); host.seed(pageFixture());
  const options = { lease: { ...host.lease }, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 50 };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  const trace: string[] = [];
  let inflight = 0, peak = 0;
  const stream: StreamHost = {
    head: () => ({ revision: engine.state.revision, branchId: engine.state.branchId, rootId: engine.state.rootId }),
    committed: id => engine.committedEvent(id), bind: engineBind(engine),
    async commit(command: Json) {
      inflight++; peak = Math.max(peak, inflight);
      try {
        const ack = await engine.submit(command as EngineCommand);
        // Rendering follows the durable ack and finishes before the call returns.
        trace.push(`render:${engine.lastSeq}`);
        return { ...ack, revision: engine.state.revision, rendered: { resets: [] } };
      } finally { inflight--; }
    },
  };
  return { host, engine, stream, trace, peak: () => peak, reopen: () => CanvasEngine.open(host, 'canvas-a', options) };
}
const statuses = (results: RecordResult[]) => results.map(r => r.status === 'committed' ? 'committed' : `${r.status}:${(r as { code?: string }).code}`);

test('each record commits and renders before the next chunk or EOF', async () => {
  const { stream, engine, trace } = await harness();
  const session = new StreamSession(stream);
  const first = await session.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n'));
  // Both records are durable and rendered while the stream is still open.
  assert.deepEqual(statuses(first.results), ['committed', 'committed']);
  assert.deepEqual(trace, ['render:1', 'render:2']);
  assert.equal(engine.state.nodes['n-a'].props.text, 'one');
  assert.equal(session.state, 'open');
  const last = await session.end();
  assert.equal(last.state, 'closed');
  assert.deepEqual(last.results, []);
});
test('a partial record never mutates and a split record applies once, whole', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  const line = bytes(rec('a', 'héllo 😀') + '\n');
  const cut = line.indexOf(0xc3) + 1;                     // inside the two-byte é
  const first = await session.write(line.slice(0, cut));
  assert.deepEqual(first.results, []); assert.equal(engine.lastSeq, 0);
  const second = await session.write(line.slice(cut));
  assert.deepEqual(statuses(second.results), ['committed']);
  assert.equal(engine.state.nodes['n-a'].props.text, 'héllo 😀'); assert.equal(engine.lastSeq, 1);
});
test('EOF inside a record rejects it and applies nothing', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  await session.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two').slice(0, 30)));
  const done = await session.end();
  assert.deepEqual(statuses(done.results), ['rejected:incomplete']);
  assert.equal(engine.lastSeq, 1); assert.ok(!Object.hasOwn(engine.state.nodes, 'n-b'));
});
test('valid records on both sides of a malformed or refused one still commit', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  const refused = JSON.stringify({ id: 'bad-ref', ops: [{ op: 'set', id: 'absent', props: { a: 1 } }] });
  const unknownKey = JSON.stringify({ id: 'bad-key', ops: [{ op: 'add', to: 'page', id: 'x', type: 'text', props: {}, extra: 1 }] });
  const out = await session.write(bytes([rec('a', 'one'), '{not json', unknownKey, refused, rec('b', 'two')].join('\n') + '\n'));
  assert.deepEqual(statuses(out.results), ['committed', 'rejected:invalid_json', 'rejected:invalid_compact', 'refused:scope', 'committed']);
  assert.deepEqual(out.results.map(r => r.line), [1, 2, 3, 4, 5]);
  assert.equal(engine.lastSeq, 2);
  assert.deepEqual(engine.state.nodes.page.children.slice(-2), ['n-a', 'n-b']);
  assert.equal(session.state, 'open');
});
test('a retry after a lost acknowledgment returns the original ack and commits nothing new', async () => {
  const { stream, engine, host, reopen } = await harness();
  host.loseAck = true;
  const lost = new StreamSession(stream);
  const out = await lost.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n'));
  // The commit happened but its acknowledgment never arrived: the record is refused/uncertain.
  assert.equal(host.bundle.lastSeq, 1);
  assert.notEqual(out.results[0].status, 'committed');
  assert.equal(lost.state, 'halted');
  // A new stream resumes from the same record IDs against the recovered engine.
  const recovered = await reopen();
  const resumed: StreamHost = { ...stream, head: () => ({ revision: recovered.state.revision, branchId: recovered.state.branchId, rootId: recovered.state.rootId }),
    committed: id => recovered.committedEvent(id), bind: engineBind(recovered),
    async commit(command) { const ack = await recovered.submit(command as EngineCommand); return { ...ack, revision: recovered.state.revision }; } };
  const retry = new StreamSession(resumed);
  const done = await retry.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n'));
  assert.deepEqual(done.results.map(r => r.status === 'committed' && r.duplicate), [true, false]);
  assert.equal(host.bundle.lastSeq, 2);
  const first = done.results[0] as { firstSeq: number };
  assert.equal(first.firstSeq, 1);
  assert.deepEqual(recovered.state.nodes.page.children.slice(-2), ['n-a', 'n-b']);
  void engine;
});
test('reusing a record ID with different content is refused, never merged', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  await session.write(bytes(rec('a', 'one') + '\n'));
  const second = new StreamSession(stream);
  const out = await second.write(bytes(rec('a', 'DIFFERENT') + '\n'));
  assert.deepEqual(statuses(out.results), ['refused:duplicate']);
  assert.equal(engine.state.nodes['n-a'].props.text, 'one'); assert.equal(engine.lastSeq, 1);
});
test('a concurrent writer makes the next record refuse; the stream halts instead of expanding against the new head', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  await session.write(bytes(rec('a', 'one') + '\n'));
  // Another producer commits a full command on top of the stream's last acknowledged head.
  await engine.submit({ eventId: 'other-1', actorId: 'other', scopeId: 'page', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: 'other-1',
    operations: [{ op: 'text', nodeId: 'main', text: 'changed elsewhere' }] });
  const headAfterOther = engine.state.revision;
  const out = await session.write(bytes(rec('b', 'two') + '\n' + rec('c', 'three') + '\n'));
  assert.deepEqual(statuses(out.results), ['refused:stale', 'halted:stream_halted']);
  assert.equal(session.state, 'halted');
  assert.equal(engine.state.revision, headAfterOther); assert.ok(!Object.hasOwn(engine.state.nodes, 'n-b'));
  // Resync is an explicit new stream starting at the current head, with the same record ID.
  const fresh = new StreamSession(stream);
  const retry = await fresh.write(bytes(rec('b', 'two') + '\n'));
  assert.deepEqual(statuses(retry.results), ['committed']);
});
test('an explicit expected head that differs from the journal head refuses', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  const out = await session.write(bytes(JSON.stringify({ id: 'a', at: 'f'.repeat(64), ops: [{ op: 'add', to: 'page', id: 'x', type: 'text', props: { text: 'x' } }] }) + '\n'));
  assert.deepEqual(statuses(out.results), ['refused:stale']); assert.equal(engine.lastSeq, 0);
});
test('full engine commands pass through, then compact records continue from the new head', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream);
  const full = JSON.stringify({ eventId: 'full-1', actorId: 'p', scopeId: 'page', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'full-1',
    operations: [{ op: 'text', nodeId: 'main', text: 'full command' }] });
  const out = await session.write(bytes(full + '\n' + rec('a', 'one') + '\n'));
  assert.deepEqual(statuses(out.results), ['committed', 'committed']);
  assert.equal(engine.state.nodes.main.props.text, 'full command');
});
test('backpressure: a bounded call budget, no overlapping commits, and a refused write while work is pending', async () => {
  const { stream, engine, peak } = await harness();
  const session = new StreamSession(stream, { maxCommitsPerCall: 2 });
  const input = bytes([1, 2, 3, 4, 5].map(i => rec(`r${i}`, `t${i}`)).join('\n') + '\n');
  const first = await session.write(input);
  assert.deepEqual(statuses(first.results), ['committed', 'committed']);
  assert.equal(first.pending, 3); assert.equal(engine.lastSeq, 2);
  await assert.rejects(session.write(bytes(rec('late', 'x') + '\n')), (e: { code?: string }) => e.code === 'stream_backpressure');
  assert.equal(engine.lastSeq, 2);
  const second = await session.drain();
  assert.deepEqual(statuses(second.results), ['committed', 'committed']); assert.equal(second.pending, 1);
  const third = await session.drain();
  assert.deepEqual(statuses(third.results), ['committed']); assert.equal(third.pending, 0);
  assert.equal(peak(), 1);
  assert.equal(engine.lastSeq, 5);
  // Pending work was never lost or reordered.
  assert.deepEqual(engine.state.nodes.page.children.slice(-5), ['n-r1', 'n-r2', 'n-r3', 'n-r4', 'n-r5']);
});
test('end drains remaining records and then reports the partial tail', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream, { maxCommitsPerCall: 1 });
  await session.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n' + rec('c', 'three').slice(0, 20)));
  const ending = await session.end();
  assert.equal(ending.state, 'closing'); assert.equal(ending.pending > 0, true);
  const final = await session.drain();
  assert.equal(final.state, 'closed');
  assert.equal(engine.lastSeq, 2); assert.ok(!Object.hasOwn(engine.state.nodes, 'n-c'));
});
test('an oversized record is rejected without stopping the stream', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream, { maxLineBytes: 200 });
  const huge = rec('big', 'x'.repeat(400));
  const out = await session.write(bytes(rec('a', 'one') + '\n' + huge + '\n' + rec('b', 'two') + '\n'));
  assert.deepEqual(statuses(out.results), ['committed', 'rejected:oversized', 'committed']);
  assert.equal(engine.lastSeq, 2);
});
test('disconnect discards the partial record and pending work; nothing half-applied remains', async () => {
  const { stream, engine, host } = await harness();
  const session = new StreamSession(stream, { maxCommitsPerCall: 1 });
  await session.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n' + rec('c', 'three').slice(0, 25)));
  assert.equal(engine.lastSeq, 1);
  session.abort();
  assert.equal(session.state, 'closed'); assert.equal(session.pending, 0);
  await assert.rejects(session.drain(), (e: { code?: string }) => e.code === 'stream_closed');
  assert.equal(engine.lastSeq, 1); assert.equal(host.bundle.lastSeq, 1);
  assert.ok(!Object.hasOwn(engine.state.nodes, 'n-b') && !Object.hasOwn(engine.state.nodes, 'n-c'));
  // The producer re-sends from the first unacknowledged record with the same IDs.
  const next = new StreamSession(stream);
  const done = await next.write(bytes(rec('a', 'one') + '\n' + rec('b', 'two') + '\n' + rec('c', 'three') + '\n'));
  assert.deepEqual(done.results.map(r => r.status === 'committed' && r.duplicate), [true, false, false]);
  assert.equal(engine.lastSeq, 3);
});

// Registry: sequence numbers, idempotent chunk retry, idle expiry and bounds.
const envelope = (stream: string, seq: number, extra: Record<string, unknown>) => ({ v: 1, stream, seq, ...extra });
const b64 = (text: string) => Buffer.from(text).toString('base64');
test('registry replays the cached reply for a repeated chunk and refuses gaps', async () => {
  const { stream, engine } = await harness();
  const registry = new StreamRegistry(() => stream);
  const first = await registry.handle(envelope('s1', 1, { data: b64(rec('a', 'one') + '\n') }));
  assert.equal(engine.lastSeq, 1);
  const again = await registry.handle(envelope('s1', 1, { data: b64(rec('a', 'one') + '\n') }));
  assert.deepEqual(again, first); assert.equal(engine.lastSeq, 1);
  await assert.rejects(registry.handle(envelope('s1', 1, { data: b64(rec('z', 'other') + '\n') })), (e: { code?: string }) => e.code === 'stream_sequence');
  await assert.rejects(registry.handle(envelope('s1', 3, { data: b64('{}\n') })), (e: { code?: string }) => e.code === 'stream_sequence');
  await assert.rejects(registry.handle(envelope('missing', 2, { data: b64('{}\n') })), (e: { code?: string }) => e.code === 'stream_unknown');
  const closed = await registry.handle(envelope('s1', 2, { end: true }));
  assert.equal(closed.state, 'closed');
});
test('registry rejects malformed envelopes and oversized chunks', async () => {
  const { stream } = await harness();
  const registry = new StreamRegistry(() => stream);
  for (const bad of [null, 'x', { v: 2, stream: 's', seq: 1, end: true }, { v: 1, stream: '', seq: 1, end: true }, { v: 1, stream: 's', seq: 0, end: true },
    { v: 1, stream: 's', seq: 1 }, { v: 1, stream: 's', seq: 1, end: true, data: 'AAAA' }, { v: 1, stream: 's', seq: 1, data: '!!!!' },
    { v: 1, stream: 's', seq: 1, data: 'A'.repeat(40000) }, { v: 1, stream: 's', seq: 1, end: true, extra: 1 }]) {
    await assert.rejects(registry.handle(bad), (e: { code?: string }) => e.code === 'stream_envelope', JSON.stringify(bad)?.slice(0, 60));
  }
});
test('registry expires idle streams on disconnect and bounds concurrent streams', async () => {
  const { stream, engine } = await harness();
  let clock = 0;
  const registry = new StreamRegistry(() => stream, { idleMs: 1000, maxStreams: 2, now: () => clock });
  await registry.handle(envelope('s1', 1, { data: b64(rec('a', 'one') + '\n' + rec('b', 'two').slice(0, 20)) }));
  await registry.handle(envelope('s2', 1, { data: b64('') }));
  await assert.rejects(registry.handle(envelope('s3', 1, { data: b64('') })), (e: { code?: string }) => e.code === 'stream_limit');
  clock = 5000;
  // The disconnected producer never finishes record b. Its stream expires; nothing partial applies.
  await assert.rejects(registry.handle(envelope('s1', 2, { data: b64('"}\n') })), (e: { code?: string }) => e.code === 'stream_unknown');
  assert.equal(engine.lastSeq, 1); assert.ok(!Object.hasOwn(engine.state.nodes, 'n-b'));
  const fresh = await registry.handle(envelope('s3', 1, { data: b64(rec('b', 'two') + '\n') }));
  assert.deepEqual(statuses(fresh.results), ['committed']);
});
test('abort envelope closes a stream and drops buffered bytes', async () => {
  const { stream, engine } = await harness();
  const registry = new StreamRegistry(() => stream);
  await registry.handle(envelope('s1', 1, { data: b64(rec('a', 'one').slice(0, 20)) }));
  const out = await registry.handle(envelope('s1', 2, { abort: true }));
  assert.equal(out.state, 'closed'); assert.equal(engine.lastSeq, 0);
  await assert.rejects(registry.handle(envelope('s1', 3, { drain: true })), (e: { code?: string }) => e.code === 'stream_unknown');
});

// One `stages` record carries a whole screen. It expands into small records, each committed and rendered.
const screen = { id: 'win', type: 'VStack', props: { gap: 8, appearance: 'dark' }, kids: [
  { id: 'title', type: 'Text', props: { text: 'Settings', style: 'title' } },
  { id: 'row', type: 'HStack', props: { gap: 4 }, kids: [{ id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } }] }] };
const stagesLine = (id = 'screen-1', tree: unknown = screen) => JSON.stringify({ id, stages: { to: 'page', tree } });
test('a stages record commits skeleton, content, then polish as separate labeled transactions', async () => {
  const { stream, engine, trace } = await harness();
  const session = new StreamSession(stream);
  const out = await session.write(bytes(stagesLine() + '\n'));
  const committed = out.results.filter((r): r is Extract<RecordResult, { status: 'committed' }> => r.status === 'committed');
  assert.deepEqual([...new Set(committed.map(r => r.stage))], ['skeleton', 'content', 'polish']);
  assert.ok(committed.length >= 4, 'each stage is more than one transaction in total');
  assert.deepEqual(committed.map(r => r.eventId).slice(0, 2), ['screen-1-skeleton-1', 'screen-1-skeleton-2']);
  assert.equal(trace.length, committed.length, 'every record rendered');
  assert.deepEqual(engine.state.nodes.save.props, { title: 'Save', role: 'default' });
  assert.deepEqual(engine.state.nodes.win.props, { gap: 8, appearance: 'dark' });
  assert.equal(out.results.every(r => r.line === 1), true);
});
test('a stages record retried after a cut commits each record once', async () => {
  const { stream, engine } = await harness();
  const first = new StreamSession(stream, { maxCommitsPerCall: 2 });
  await first.write(bytes(stagesLine() + '\n'));
  assert.equal(engine.lastSeq, 2);                        // the intent binding, then the first skeleton record
  first.abort();                                          // disconnect with records still pending
  const retry = new StreamSession(stream);
  const out = await retry.write(bytes(stagesLine() + '\n'));
  const flags = out.results.map(r => r.status === 'committed' && r.duplicate);
  assert.deepEqual(flags.slice(0, 1), [true]); assert.ok(flags.slice(1).every(f => f === false));
  assert.equal(engine.lastSeq, out.results.length + 1);
  assert.equal(Object.keys(engine.state.nodes).filter(id => id === 'save').length, 1);
});
test('a stages record respects the per-call budget and a malformed or oversized one is rejected whole', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream, { maxCommitsPerCall: 2 });
  const first = await session.write(bytes(stagesLine() + '\n'));
  assert.equal(first.results.length, 1); assert.ok(first.pending > 0);   // the binding used one of the two commits
  await assert.rejects(session.write(bytes('{}\n')), (e: { code?: string }) => e.code === 'stream_backpressure');
  while (session.pending) await session.drain();
  const kids = Array.from({ length: 600 }, (_, i) => ({ id: `k${i}`, type: 'Text', props: { text: 'x' } }));
  const bad = [stagesLine('big', { id: 'big', type: 'VStack', kids }), JSON.stringify({ id: 'x', stages: { to: 'page' } }), JSON.stringify({ id: 'y', ops: [], stages: {} })];
  const seq = engine.lastSeq;
  const out = await new StreamSession(stream).write(bytes(bad.join('\n') + '\n'));
  assert.deepEqual(statuses(out.results), ['rejected:invalid_compact', 'rejected:invalid_compact', 'rejected:invalid_compact']);
  assert.equal(engine.lastSeq, seq);
});
test('a stale base halts a staged screen, and the unstaged records are reported halted', async () => {
  const { stream, engine } = await harness();
  const session = new StreamSession(stream, { maxCommitsPerCall: 1 });
  await session.write(bytes(stagesLine() + '\n'));
  await engine.submit({ eventId: 'other', actorId: 'o', scopeId: 'page', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'other', operations: [{ op: 'text', nodeId: 'main', text: 'elsewhere' }] });
  const out = await session.drain();
  assert.equal(out.results[0].status, 'refused'); assert.equal(session.state, 'halted');
  while (session.pending) await session.drain();
  assert.ok(!Object.hasOwn(engine.state.nodes, 'save'), 'the screen stopped at the conflict');
});
