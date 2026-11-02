import test from 'node:test';
import assert from 'node:assert/strict';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { prepareMutation, replay, eventEnvelopeSchema } from '../src/engine/events.ts';
import { reduce } from '../src/engine/reduce.ts';
test('replay separates journal sequence and design revisions', () => {
  const initial = pageFixture(), command = setPropsCommand(initial, 'sidebar', { width: 240 });
  const event = { ...prepareMutation(initial, command, { canvasId: 'canvas-a', sessionId: 'session-a' }), seq: 1 };
  const feedback = { ...event, seq: 2, eventId: 'feedback-a', kind: 'feedback', baseRevision: event.revision,
    payload: { threadId: 'thread-a', nodeId: 'sidebar', subjectRevision: initial.revision, text: 'narrower', status: 'open', fallback: { label: 'Sidebar', ancestry: ['page'], cropHash: null } } };
  const result = replay(initial, [event, feedback]);
  assert.deepEqual(result.state, reduce(initial, command)); assert.equal(result.lastSeq, 2);
  assert.deepEqual(replay(initial, [event, feedback]), result);
  assert.throws(() => replay(initial, [{ ...event, seq: 2 }]));
  assert.throws(() => replay(initial, [{ ...event, revision: 'forged' }]));
  assert.throws(() => replay(initial, [event, { ...feedback, canvasId: 'foreign' }]));
  assert.throws(() => eventEnvelopeSchema.parse({ ...event, schemaVersion: 2 }));
});
test('snapshot plus tail reconstructs full replay and feedback preserves a fresh base', () => {
  const initial = pageFixture(), a = setPropsCommand(initial, 'sidebar', { width: 240 });
  const first = { ...prepareMutation(initial, a, { canvasId: 'canvas-a', sessionId: 'session-a' }), seq: 1 };
  const middle = replay(initial, [first]).state;
  const b = { ...setPropsCommand(middle, 'main', { text: 'B' }), eventId: 'event-b', transactionId: 'transaction-b' };
  const second = { ...prepareMutation(middle, b, { canvasId: 'canvas-a', sessionId: 'session-a' }), seq: 2 };
  const full = replay(initial, [first, second]);
  const tail = replay(middle, [second], 1, { canvasId: 'canvas-a', sessionId: 'session-a' });
  assert.deepEqual(tail.state, full.state);
  assert.equal(tail.lastSeq, full.lastSeq);
  assert.equal(full.revisions[1].parentRevision, full.revisions[0].id);
  assert.throws(() => replay(initial, [first, { ...first, seq: 2 }]));
  assert.throws(() => replay(initial, [{ ...first, payload: { ...a, actorId: 'forged' } }]));
});
