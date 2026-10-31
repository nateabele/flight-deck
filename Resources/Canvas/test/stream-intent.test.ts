import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import type { EngineCommand, Json } from '../src/engine/protocol.ts';
import { StreamSession } from '../src/stream/producer.ts';
import type { StreamHost, RecordResult } from '../src/stream/producer.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';

// R2: a staged record's parent ID is bound, durably and at its first commit, to the complete original
// intent. A retry may resume the same intent; it can never splice different content into a committed prefix.
const bytes = (text: string) => new TextEncoder().encode(text);
async function rig() {
  const host = new MemoryCanvasHost(); host.seed(pageFixture());
  const options = { lease: { ...host.lease }, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 50 };
  const make = (engine: CanvasEngine): StreamHost => ({
    head: () => engine.head, committed: id => engine.committedEvent(id),
    async commit(command: Json) { const ack = await engine.submit(command as EngineCommand); return { ...ack, revision: engine.head.revision }; },
    async bind(eventId: string, intentHash: string) {
      const ack = await engine.submitMetadata({ eventId, actorId: 'producer', scopeId: engine.head.rootId, transactionId: eventId, kind: 'diagnostic', payload: { code: 'stream.stages', explanation: intentHash } });
      return { ...ack, revision: engine.head.revision };
    },
  } as StreamHost);
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  return { host, engine, make, reopen: async () => { const next = await CanvasEngine.open(host, 'canvas-a', options); return { engine: next, stream: make(next) }; }, stream: make(engine) };
}
const screen = (text: string, extra: Record<string, unknown> = {}) => JSON.stringify({ id: 'retry-parent', stages: { to: 'page', tree: { id: 'box', type: 'VStack', props: { gap: 4 },
  kids: [{ id: 'label', type: 'Text', props: { text, ...extra } }] } } });
const codes = (results: RecordResult[]) => results.map(r => r.status === 'committed' ? `committed${r.duplicate ? ':dup' : ''}` : `${r.status}:${(r as { code?: string }).code}`);

for (const budget of [1, 2, 3]) {
  test(`R2: changed content on a retry of a staged record interrupted after ${budget} commit(s) is refused before any new child commits`, async () => {
    const { stream, engine } = await rig();
    const first = new StreamSession(stream, { maxCommitsPerCall: budget });
    await first.write(bytes(screen('ORIGINAL') + '\n'));
    first.abort();
    const seq = engine.lastSeq;
    const out = await new StreamSession(stream).write(bytes(screen('CHANGED') + '\n'));
    assert.ok(codes(out.results).includes('refused:duplicate'), JSON.stringify(out.results));
    assert.equal(engine.lastSeq, seq, 'no new child was committed');
    assert.notEqual(engine.state.nodes.label?.props.text, 'CHANGED');
    assert.ok(!out.results.some(r => r.status === 'committed' && !r.duplicate));
  });
}
test('R2: the binding survives an engine reopen; a changed polish prop or child structure is refused, the identical retry resumes', async () => {
  const { stream, engine, reopen } = await rig();
  const first = new StreamSession(stream, { maxCommitsPerCall: 2 });
  await first.write(bytes(screen('ORIGINAL', { style: 'caption' }) + '\n'));
  first.abort();
  const done = engine.lastSeq;
  const reopened = await reopen();
  for (const changed of [screen('ORIGINAL', { style: 'title' }), screen('ORIGINAL', { style: 'caption', extra: 1 }),
    JSON.stringify({ id: 'retry-parent', stages: { to: 'page', tree: { id: 'box', type: 'VStack', props: { gap: 4 }, kids: [{ id: 'label', type: 'Text', props: { text: 'ORIGINAL', style: 'caption' } }, { id: 'extra', type: 'Text', props: { text: 'new' } }] } } })]) {
    const out = await new StreamSession(reopened.stream).write(bytes(changed + '\n'));
    assert.ok(codes(out.results).includes('refused:duplicate'), JSON.stringify(out.results));
    assert.equal(reopened.engine.lastSeq, done);
  }
  const resumed = await new StreamSession(reopened.stream).write(bytes(screen('ORIGINAL', { style: 'caption' }) + '\n'));
  assert.ok(resumed.results.every(r => r.status === 'committed'), JSON.stringify(resumed.results));
  assert.ok(resumed.results.some(r => r.status === 'committed' && r.duplicate), 'the original acknowledgments are returned');
  assert.deepEqual(reopened.engine.state.nodes.label.props, { text: 'ORIGINAL', style: 'caption' });
});
test('R2: a completed staged record answers the same retry with its original acknowledgments', async () => {
  const { stream, engine } = await rig();
  await new StreamSession(stream).write(bytes(screen('ORIGINAL') + '\n'));
  const seq = engine.lastSeq;
  const again = await new StreamSession(stream).write(bytes(screen('ORIGINAL') + '\n'));
  assert.ok(again.results.every(r => r.status === 'committed' && r.duplicate));
  assert.equal(engine.lastSeq, seq);
});
