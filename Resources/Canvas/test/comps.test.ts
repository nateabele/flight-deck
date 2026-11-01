import test from 'node:test';
import assert from 'node:assert/strict';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { openComp, declaration, rootProps, phone, desktop } from './fixtures/comp.ts';
import type { Command, DocumentState, Json } from '../src/engine/protocol.ts';

const refusal = async (promise: Promise<unknown>, code = 'screens') => assert.rejects(promise, (error: { code?: string; message?: string }) => error.code === code);

test('root props declare screens and viewports and the render plan keeps them as document metadata', async () => {
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  assert.deepEqual(engine.state.nodes.root.props.screens, declaration().screens);
  assert.doesNotThrow(() => createRenderPlan(engine.state), 'declaration props must not make the kit refuse the root');
});

test('a screen id that names no node is refused and nothing is committed', async () => {
  const { engine } = await openComp();
  const before = engine.lastSeq;
  await refusal(engine.submit(rootProps(engine.state, declaration({ screens: [{ id: 'home', label: 'Home' }, { id: 'ghost', label: 'Ghost' }] }))));
  assert.equal(engine.lastSeq, before);
  assert.equal(engine.state.nodes.root.props.screens, undefined);
});

test('the engine refuses unsafe, duplicate, nested, root and nonsensical declarations', async () => {
  const { engine } = await openComp();
  const bad: Record<string, Json>[] = [
    declaration({ screens: [{ id: '../etc', label: 'x' }] }), declaration({ screens: [{ id: 'a/b', label: 'x' }] }), declaration({ screens: [{ id: 'home@x', label: 'x' }] }),
    declaration({ screens: [{ id: 'home', label: 'A' }, { id: 'home', label: 'B' }] }),
    declaration({ screens: [{ id: 'home', label: 'A' }, { id: 'home-title', label: 'inside home' }] }),
    declaration({ screens: [{ id: 'root', label: 'all' }] }),
    declaration({ screens: [{ id: 'home', label: '' }] }), declaration({ screens: [{ id: 'home', label: 'A', extra: 1 }] }),
    declaration({ viewports: [{ ...phone, width: 0 }] }), declaration({ viewports: [{ ...phone, height: 99999 }] }), declaration({ viewports: [{ ...phone, width: 390.5 }] }),
    declaration({ viewports: [phone, { ...desktop, id: 'phone' }] }), declaration({ viewports: [{ ...phone, id: 'a b' }] }), declaration({ viewports: [{ ...phone, profile: '' }] }),
    declaration({ defaultScreen: 'settings-name' }), declaration({ defaultViewport: 'tablet' }), declaration({ screens: 'home' }),
    declaration({ screens: Array.from({ length: 33 }, (_, i) => ({ id: 'home', label: String(i) })) }),
  ];
  for (const [index, props] of bad.entries()) await assert.rejects(engine.submit(rootProps(engine.state, props)), (error: { code?: string; name?: string }) => error.code === 'screens' || error.name === 'ZodError', `declaration ${index} was accepted`);
  assert.equal(engine.lastSeq, 0);
});

test('removing a declared screen node is refused until the declaration drops it', async () => {
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  const remove = (state: DocumentState, nodeId: string, eventId: string): Command => ({ eventId, actorId: 'producer', scopeId: 'root', branchId: state.branchId, baseRevision: state.revision, transactionId: eventId, operations: [{ op: 'remove', nodeId }] });
  await refusal(engine.submit(remove(engine.state, 'settings', 'rm-1')));
  await engine.submit({ ...rootProps(engine.state, { screens: [{ id: 'home', label: 'Home' }] }), operations: [
    { op: 'setProps', nodeId: 'root', set: { screens: [{ id: 'home', label: 'Home' }] }, unset: [] }, { op: 'remove', nodeId: 'settings' }] });
  assert.equal(Object.hasOwn(engine.state.nodes, 'settings'), false);
});

test('a document without a declaration is untouched', async () => {
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, { appearance: 'light' }));
  assert.equal(engine.state.nodes.root.props.screens, undefined);
});

// ---- feedback names the reviewed checkpoint and the intake thread that receives it ----
import { checkpoint, openPinned } from './fixtures/comp.ts';
import { hashJson } from '../src/engine/hash.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { importLegacyHtml } from '../src/project/legacy-import.ts';
import { deliverySchema } from '../src/engine/protocol.ts';
import type { FeedbackCommand } from '../src/engine/protocol.ts';

async function reviewed() {
  const rig = await openPinned();
  await rig.engine.submit(rootProps(rig.engine.state, declaration()));
  await checkpoint(rig.engine, 'comp-r1');
  const subject = rig.engine.state.revision;
  await rig.engine.submit({ kind: 'annotation.create', eventId: 'c1', actorId: 'canvas-user', threadId: 't1', nodeId: 'home-title', subjectRevision: subject, text: 'Make this friendlier', cropHash: null });
  return { ...rig, subject };
}
const intakeThread = { kind: 'intakeThread' as const, intakeId: '6F9619FF-8B86-D011-B42D-00C04FC964FF', threadId: 'thread-1' };

test('frozen feedback names the retained checkpoint of the subject revision', async () => {
  const { engine, subject } = await reviewed();
  const frozen = engine.freezeFeedback(subject, { nodeId: 'home-title', subjectRevision: subject }, 'revise-selection');
  assert.equal(frozen.context.checkpointId, 'comp-r1');
  await engine.submit({ kind: 'annotation.reply', eventId: 'r', actorId: 'canvas-user', threadId: 't1', text: 'more' });
  await engine.submit({ eventId: 'e', actorId: 'p', scopeId: 'home-title', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'e', operations: [{ op: 'setProps', nodeId: 'home-title', set: { text: 'Hi' }, unset: [] }] });
  assert.equal(engine.freezeFeedback(engine.state.revision, null, 'send-comments').context.checkpointId, undefined, 'a revision with no checkpoint names none');
});

test('an intakeThread destination rides the descriptor into the journal and survives restart; legacy descriptors stay valid', async () => {
  const { engine, host, subject } = await reviewed();
  const frozen = engine.freezeFeedback(subject, null, 'send-comments');
  const descriptor = { messageId: 'm1', destinationSessionId: intakeThread.intakeId, destinationGeneration: 'g', action: 'send-comments' as const, contextHash: frozen.contextHash, destination: intakeThread };
  host.intents.set('intent', hashJson(descriptor));
  const command: FeedbackCommand = { kind: 'feedback.send', eventId: 'm1', actorId: 'canvas-user', descriptor, context: frozen.context };
  await host.putBlob('canvas-a', new TextEncoder().encode(JSON.stringify(frozen.context)));
  await engine.submit(command, 'intent');
  assert.deepEqual(host.deliveries.at(-1)!.destination, intakeThread);
  assert.deepEqual(engine.feedback[0].destination, intakeThread);
  const reopened = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial: (await openPinned()).initial, sessionId: 'session-a', resourceReader: (await import('./fixtures/comp.ts')).productionReader });
  assert.deepEqual(reopened.feedback[0].destination, intakeThread);
  assert.ok(deliverySchema.safeParse({ messageId: 'x', destinationSessionId: 's', action: 'send-comments', contextHash: 'a'.repeat(64) }).success);
  assert.ok(!deliverySchema.safeParse({ ...descriptor, destination: { kind: 'terminal', intakeId: 'i', threadId: 't' } }).success);
  assert.ok(!deliverySchema.safeParse({ ...descriptor, destination: { ...intakeThread, extra: 1 } }).success);
});

test('a context that names a checkpoint of another revision is refused', async () => {
  const { engine, host, subject } = await reviewed();
  await engine.submit({ eventId: 'e', actorId: 'p', scopeId: 'home-title', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'e', operations: [{ op: 'setProps', nodeId: 'home-title', set: { text: 'Hi' }, unset: [] }] });
  const frozen = engine.freezeFeedback(subject, null, 'send-comments');
  const forged = { ...frozen.context, checkpointId: 'comp-r1', subjectRevision: engine.state.revision };
  const bytes = new TextEncoder().encode(JSON.stringify(forged));
  const hash = await host.putBlob('canvas-a', bytes);
  const descriptor = { messageId: 'm2', destinationSessionId: 's', action: 'send-comments' as const, contextHash: hash };
  host.intents.set('i', hashJson(descriptor));
  await assert.rejects(engine.submit({ kind: 'feedback.send', eventId: 'm2', actorId: 'canvas-user', descriptor, context: forged }, 'i'), (error: { code?: string }) => error.code === 'feedback-context');
});

// ---- a legacy HTML import is a labeled new branch, not history it never had ----
test('legacy HTML import creates a labeled new branch and one ManagedHTML node, with no checkpoint or restore ancestry', async () => {
  const { engine } = await openComp();
  const mainHead = engine.head, before = engine.lastSeq;
  const result = await importLegacyHtml({ submit: command => engine.submit(command), head: () => engine.head, committed: id => engine.committedEvent(id), committedWithPrefix: prefix => engine.committedEventsWithPrefix(prefix) },
    { importId: 'visual-1', html: '<h1>Old screen</h1>', title: 'Old screen', actorId: 'legacy-import' }) as { branchId: string; nodeId: string; duplicate: boolean };
  assert.equal(result.branchId, 'legacy-visual-1'); assert.equal(result.duplicate, false);
  assert.equal(engine.head.branchId, 'legacy-visual-1');
  assert.equal(engine.state.nodes[result.nodeId].type, 'ManagedHTML');
  assert.equal(engine.state.nodes[result.nodeId].props.html, '<h1>Old screen</h1>');
  assert.equal(engine.lastSeq, before + 2, 'one fork and one insert, nothing else');
  const branch = engine.historyView('root').branches.find(b => b.id === 'legacy-visual-1')!;
  assert.match(branch.label, /legacy HTML/i); assert.match(branch.label, /Old screen/);
  assert.equal(branch.sourceCheckpointId, null, 'no fabricated source checkpoint');
  assert.equal(branch.forkRevision, mainHead.revision);
  assert.equal(engine.checkpoints.length, 0); assert.equal(engine.history.length, 0, 'no restore or history event');
  assert.ok(engine.historyView('root').branches.some(b => b.id === 'main'), 'the original branch is retained');
});

test('legacy HTML import is idempotent on its import id, also after a restart between its two steps', async () => {
  const { host, engine, initial } = await openComp();
  const io = (e: CanvasEngine) => ({ submit: (command: never) => e.submit(command), head: () => e.head, committed: (id: string) => e.committedEvent(id), committedWithPrefix: (prefix: string) => e.committedEventsWithPrefix(prefix) });
  const input = { importId: 'v', html: '<p>x</p>', actorId: 'legacy-import' };
  await importLegacyHtml(io(engine), input);
  const seq = engine.lastSeq;
  const again = await importLegacyHtml(io(engine), input) as { duplicate: boolean };
  assert.equal(again.duplicate, true); assert.equal(engine.lastSeq, seq);
  const reopened = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a' });
  assert.equal(((await importLegacyHtml(io(reopened), input)) as { duplicate: boolean }).duplicate, true);
  assert.equal(reopened.lastSeq, seq);
  // Only the fork was committed before the restart.
  const half = await openComp();
  const forkOnly = io(half.engine);
  let calls = 0;
  await assert.rejects(importLegacyHtml({ ...forkOnly, submit: async command => { calls += 1; if (calls === 2) throw new Error('crash'); return half.engine.submit(command); } }, input));
  const resumed = await importLegacyHtml(io(half.engine), input) as { branchId: string; duplicate: boolean };
  assert.equal(half.engine.state.nodes[`legacy-html-v`].type, 'ManagedHTML'); assert.equal(resumed.branchId, 'legacy-v');
  assert.equal(half.engine.lastSeq, 2);
});

test('legacy HTML import refuses unsafe import ids and oversized markup before committing anything', async () => {
  const { engine } = await openComp();
  const io = { submit: (command: never) => engine.submit(command), head: () => engine.head, committed: (id: string) => engine.committedEvent(id), committedWithPrefix: (prefix: string) => engine.committedEventsWithPrefix(prefix) };
  for (const importId of ['', '../x', 'a b', 'x'.repeat(65)]) await assert.rejects(importLegacyHtml(io, { importId, html: '<p/>', actorId: 'a' }));
  await assert.rejects(importLegacyHtml(io, { importId: 'big', html: 'x'.repeat(300 * 1024), actorId: 'a' }));
  assert.equal(engine.lastSeq, 0);
});

// ---- the attachment's edit contract, exercised on the real engine: restore the exact checkpoint, edit text, save r2 ----
import { restoreRequestSchema } from '../src/engine/protocol.ts';
import { currentScopeHash } from '../src/engine/restore.ts';
test('edit from an older checkpoint: restore on a new branch, text edit, save r2; r1 stays byte-identical and the preview shows the edit', async () => {
  const { engine } = await openPinned();
  await engine.submit(rootProps(engine.state, declaration()));
  await checkpoint(engine, 'comp-r1');
  const r1 = await engine.exportCheckpoint('comp-r1');
  const text = (nodeId: string, value: string, eventId: string): Command => ({ eventId, actorId: 'you', scopeId: 'root', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: eventId, operations: [{ op: 'text', nodeId, text: value }] });
  await engine.submit({ eventId: 'agent', actorId: 'agent', scopeId: 'root', branchId: 'main', baseRevision: engine.state.revision, transactionId: 'agent', operations: [{ op: 'setProps', nodeId: 'home-title', set: { text: 'Agent moved on' }, unset: [] }] });
  assert.match(engine.staticPage('home', 'phone').html, /Agent moved on/);
  const request = restoreRequestSchema.parse({ eventId: 'restore-r1', actorId: 'you', checkpointId: 'comp-r1', scopeId: 'root', expectedRevision: engine.state.revision,
    expectedScopeHash: currentScopeHash(engine.state, 'root'), statePolicy: 'preserve-compatible', insertion: null });
  const preview = await engine.previewRestore(request);
  await engine.submit({ kind: 'restore.apply', request, planHash: preview.planHash });
  assert.notEqual(engine.state.branchId, 'main', 'a restore continues on a new branch');
  assert.match(engine.staticPage('home', 'phone').html, />Welcome</);
  await engine.submit({ eventId: 'edit-1', actorId: 'you', scopeId: 'root', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: 'edit-1', operations: [{ op: 'setProps', nodeId: 'home-title', set: { text: 'Welcome back' }, unset: [] }] });
  assert.match(engine.staticPage('home', 'phone').html, /Welcome back/);
  await checkpoint(engine, 'comp-r2');
  const r2 = await engine.exportCheckpoint('comp-r2');
  assert.match(r2.html.find(p => p.path === 'home@phone.html')!.html, /Welcome back/);
  assert.deepEqual(await engine.exportCheckpoint('comp-r1'), r1, 'the earlier revision is untouched');
  assert.equal(engine.checkpoints.at(-1)!.branchId, engine.state.branchId);
  void text;
});
test('staticPage refuses a screen or viewport the root did not declare', async () => {
  const { engine } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  assert.throws(() => engine.staticPage('ghost', 'phone'), (error: { code?: string }) => error.code === 'unknown_screen');
  assert.throws(() => engine.staticPage('home', 'ghost'), (error: { code?: string }) => error.code === 'unknown_screen');
});

// ---- fix round F2: the save identity is the displayed revision and branch, decided by the engine ----
test('F2: checkpoint.create can be pinned to the displayed branch, and refuses another', async () => {
  const { engine } = await openPinned();
  const create = (checkpointId: string, expectedBranchId: string, eventId: string) => ({ kind: 'checkpoint.create' as const, eventId, actorId: 'you', checkpointId, scopeId: 'root', expectedRevision: engine.state.revision, expectedBranchId, label: checkpointId, parentCheckpointId: null, capture: null });
  await assert.rejects(engine.submit(create('r-a', 'some-other-branch', 'e-a')), (error: { code?: string }) => error.code === 'branch');
  assert.equal(engine.checkpoints.length, 0);
  await engine.submit(create('r-b', engine.state.branchId, 'e-b'));
  assert.equal(engine.checkpoints.length, 1);
});
test('F2: saving the displayed edit: a moved head is a conflict, an existing id with another identity is refused, a retry returns the original', async () => {
  const { engine, host } = await openPinned();
  await engine.submit(rootProps(engine.state, declaration()));
  const edit = (text: string, eventId: string): Command => ({ eventId, actorId: 'you', scopeId: 'root', branchId: engine.state.branchId, baseRevision: engine.state.revision, transactionId: eventId, operations: [{ op: 'setProps', nodeId: 'home-title', set: { text }, unset: [] }] });
  await engine.submit(edit('mine', 'mine'));
  const shown = { revision: engine.state.revision, branch: engine.state.branchId };
  const save = (identity: { revision: string; branch: string }, checkpointId: string, eventId: string) => ({ kind: 'checkpoint.create' as const, eventId, actorId: 'you', checkpointId, scopeId: 'root', expectedRevision: identity.revision, expectedBranchId: identity.branch, label: checkpointId, parentCheckpointId: null, capture: null });
  await engine.submit(edit('producer moved on', 'producer'));
  const before = engine.checkpoints.length;
  await assert.rejects(engine.submit(save(shown, 'r2', 'save-r2-a')), (error: { code?: string }) => error.code === 'stale');
  assert.equal(engine.checkpoints.length, before, 'a conflict creates nothing');
  const head = { revision: engine.state.revision, branch: engine.state.branchId };
  host.loseAck = true;
  await assert.rejects(engine.submit(save(head, 'r2', 'save-r2-b')), /ack-lost/);
  const again = await engine.submit(save(head, 'r2', 'save-r2-b'));
  assert.equal(again.duplicate, true, 'the retry is the original save');
  assert.equal(engine.checkpoints.filter(c => c.id === 'r2').length, 1);
  await engine.submit(edit('another edit', 'later'));
  await assert.rejects(engine.submit(save({ revision: engine.state.revision, branch: engine.state.branchId }, 'r2', 'save-r2-c')), (error: { code?: string }) => error.code === 'identity');
  assert.equal(engine.checkpoints.filter(c => c.id === 'r2').length, 1);
});
