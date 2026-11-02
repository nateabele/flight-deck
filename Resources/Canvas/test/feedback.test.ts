import test from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { contextBytes } from '../src/engine/feedback.ts';
import { hashJson } from '../src/engine/hash.ts';
import { hashBytes } from '../src/host/storage.ts';
import type { FeedbackCommand } from '../src/engine/protocol.ts';
async function setup(snapshotEvery = 2) {
  const host = new MemoryCanvasHost(), options = { initial: pageFixture(), sessionId: 'session-a', lease: host.lease, snapshotEvery };
  const engine = await CanvasEngine.open(host, 'canvas-a', options);
  await engine.submit({ kind: 'annotation.create', eventId: 'create', actorId: 'user', threadId: 'thread', nodeId: 'sidebar', subjectRevision: engine.state.revision, text: 'Original comment', cropHash: null });
  return { engine, host, options };
}
function send(engine: CanvasEngine): FeedbackCommand {
  const frozen = engine.freezeFeedback(engine.state.revision, { nodeId: 'sidebar', subjectRevision: engine.state.revision }, 'send-comments');
  return { kind: 'feedback.send', eventId: 'send', actorId: 'user', descriptor: { messageId: 'message', destinationSessionId: 'session-a', destinationGeneration: 'actual-conversation', action: 'send-comments', contextHash: frozen.contextHash }, context: frozen.context };
}
test('producer send command cannot authorize native effect or commit a failed-permission row', async () => {
  const { engine, host } = await setup(), c = send(engine), seq = engine.lastSeq;
  await assert.rejects(engine.submit(c), /delivery_authority/); assert.equal(engine.lastSeq, seq); assert.equal(host.bundle.lastSeq, seq); assert.equal(host.receipts.size, 0);
});
test('feedback descriptor/event commit together; frozen context survives newer replies and edits, advances seq only', async () => {
  const { engine, host } = await setup(), c = send(engine);
  host.intents.set('intent', hashJson(c.descriptor));
  await engine.submit({ kind: 'annotation.reply', eventId: 'later', actorId: 'user', threadId: 'thread', text: 'Later reply excluded' });
  await engine.submit(setPropsCommand(engine.state, 'search', { placeholder: 'new authored input' }));
  const revision = engine.state.revision, seq = engine.lastSeq;
  await engine.submit(c, 'intent'); assert.equal(engine.state.revision, revision); assert.equal(engine.lastSeq, seq + 1);
  assert.equal(host.deliveries.length, 1); assert.equal((host.bundle.events.at(-1)!.body as any).kind, 'feedback.sent');
  assert.deepEqual(engine.feedbackContext('message'), c.context); assert.equal(c.context.threads[0].replies.length, 0);
  assert.equal(hashBytes(await host.getBlob('canvas-a', c.descriptor.contextHash)), c.descriptor.contextHash);
});
test('engine crash after commit/lost ack and snapshot/journal recovery never generate another delivery', async () => {
  const { engine, host, options } = await setup(), c = send(engine); host.intents.set('intent', hashJson(c.descriptor)); host.loseAck = true;
  await assert.rejects(engine.submit(c, 'intent'), /ack-lost/); host.intents.clear();
  for (const snapshot of [true, false]) {
    if (!snapshot) host.bundle.snapshot = null;
    const recovered = await CanvasEngine.open(host, 'canvas-a', options);
    const ack = await recovered.submit(c); assert.equal(ack.duplicate, true); assert.equal(host.deliveries.length, 1); assert.equal(recovered.feedback.length, 1);
  }
});
test('metadata feedback does not stale an authored restore comparison', async () => {
  const { engine } = await setup();
  await engine.submit({ kind: 'checkpoint.create', eventId: 'cp', actorId: 'user', checkpointId: 'C1', scopeId: 'page', expectedRevision: engine.state.revision, label: 'Original', parentCheckpointId: null, capture: null });
  await engine.submit(setPropsCommand(engine.state, 'sidebar', { width: 320 }));
  const request = { eventId: 'restore', actorId: 'user', scopeId: 'sidebar', direction: 'select' as const, targetId: 'C1', expectedRevision: engine.state.revision, statePolicy: 'preserve-compatible' as const, insertion: null };
  const plan = await engine.previewHistory(request);
  await engine.submit({ kind: 'annotation.reply', eventId: 'reply', actorId: 'user', threadId: 'thread', text: 'Unrelated feedback' });
  await engine.submit({ kind: 'history.apply', request, planHash: plan.planHash }); assert.equal(engine.state.nodes.sidebar.props.width, 160);
});
test('explicit crop goes through blob address and all transitive send references are indexed; no default screenshot', async () => {
  const host = new MemoryCanvasHost(), initial = pageFixture(); const appends: any[] = [];
  const append = host.append.bind(host); host.append = async r => { appends.push(structuredClone(r)); return append(r); };
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  const crop = await host.putBlob('canvas-a', new Uint8Array([1, 2, 3]));
  await engine.submit({ kind: 'annotation.create', eventId: 'crop', actorId: 'user', threadId: 'thread', nodeId: 'sidebar', subjectRevision: initial.revision, text: 'Explicit redacted attachment', cropHash: crop });
  const c = send(engine); host.intents.set('intent', hashJson(c.descriptor)); await engine.submit(c, 'intent');
  assert.ok(appends[0].blobRefs.includes(crop)); assert.ok(appends[1].blobRefs.includes(crop)); assert.ok(appends[1].blobRefs.includes(c.descriptor.contextHash));
  const bytes = contextBytes(c.context); assert.equal(hashBytes(bytes), c.descriptor.contextHash);
});
test('send inputs cloned before queued work; storage rejection never publishes descriptor', async () => {
  const { engine, host } = await setup(), c = send(engine); host.intents.set('intent', hashJson(c.descriptor));
  const p = engine.submit(c, 'intent'); c.context.threads[0].text = 'mutated'; await p;
  assert.equal(engine.feedbackContext('message')!.threads[0].text, 'Original comment');
});
test('storage rejection publishes no delivery, receipt, or feedback event', async () => {
  const { engine, host } = await setup(), c = send(engine); host.intents.set('intent', hashJson(c.descriptor));
  const seq = engine.lastSeq; host.failNextAppend('disk full');
  await assert.rejects(engine.submit(c, 'intent'), /disk full/);
  assert.equal(host.deliveries.length, 0); assert.equal(host.receipts.size, 0); assert.equal(engine.feedback.length, 0); assert.equal(engine.lastSeq, seq); assert.equal(host.bundle.lastSeq, seq);
});
test('frozen context states the requested action and the thread author', async () => {
  const { engine } = await setup(), selection = { nodeId: 'sidebar', subjectRevision: engine.state.revision };
  const revise = engine.freezeFeedback(engine.state.revision, selection, 'revise-selection');
  const comments = engine.freezeFeedback(engine.state.revision, selection, 'send-comments');
  assert.equal(revise.context.action, 'revise-selection'); assert.equal(comments.context.action, 'send-comments');
  assert.notEqual(revise.contextHash, comments.contextHash);
  assert.equal(revise.context.threads[0].actorId, 'user'); assert.equal(engine.annotations[0].actorId, 'user');
  assert.match(new TextDecoder().decode(contextBytes(revise.context)), /"action":"revise-selection"/);
});
test('a commit whose context action differs from its descriptor action is refused', async () => {
  const { engine, host } = await setup(), c = send(engine);
  c.context.action = 'revise-selection'; c.descriptor.contextHash = hashBytes(contextBytes(c.context)); host.intents.set('intent', hashJson(c.descriptor));
  await assert.rejects(engine.submit(c, 'intent'), /context action differs/);
});
test('legacy v1 records without actorId or action replay with their original hashes', async () => {
  const { engine, host, options } = await setup();
  // A pre-change journal: thread payload has no actorId, and the frozen context has no action.
  for (const e of host.bundle.events) { const body = e.body as any; if (body.kind === 'annotation.changed') delete body.payload.actorId; }
  const legacy = engine.freezeFeedback(engine.state.revision, { nodeId: 'sidebar', subjectRevision: engine.state.revision }, 'send-comments');
  const context = structuredClone(legacy.context) as any; delete context.action; delete context.threads[0].actorId;
  const bytes = contextBytes(context), contextHash = hashBytes(bytes);
  assert.ok(!new TextDecoder().decode(bytes).includes('action') && !new TextDecoder().decode(bytes).includes('actorId'));
  const recovered = await CanvasEngine.open(host, 'canvas-a', options);
  assert.equal(recovered.annotations[0].actorId, undefined);
  const frozen = recovered.freezeFeedback(recovered.state.revision, null, 'send-comments');
  assert.equal(frozen.context.threads[0].actorId, undefined);
  const command: FeedbackCommand = { kind: 'feedback.send', eventId: 'legacy-send', actorId: 'user', descriptor: { messageId: 'legacy', destinationSessionId: 'session-a', action: 'send-comments', contextHash }, context };
  host.intents.set('intent', hashJson(command.descriptor)); await host.putBlob('canvas-a', bytes);
  await recovered.submit(command, 'intent');
  const again = await CanvasEngine.open(host, 'canvas-a', options);
  assert.equal(again.feedback.length, 1); assert.equal(again.feedback[0].contextHash, contextHash); assert.equal(again.feedbackContext('legacy')!.action, undefined);
});
