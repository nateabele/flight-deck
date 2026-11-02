// Fix round 1 (whole-branch review I5): `html.import` binds its import ID to the complete submitted intent before its first
// committed step, so a changed retry is refused whether the import completed or was interrupted, and an identical retry
// resumes with its original acknowledgments. Driven through the production engine, the real bridge codec and the real
// native bridge/SQLite (test/fixtures/native-host.ts) with the same host shape the shell hands importLegacyHtml.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { CanvasEngine } from '../src/engine/commit.ts';
import { createDocument } from '../src/engine/model.ts';
import { importLegacyHtml } from '../src/project/legacy-import.ts';
import { NativeHostProcess, nativeHostAvailable } from '../test/fixtures/native-host.ts';

const skip = nativeHostAvailable ? false : 'native host not built (scripts/build-canvas-native-host.sh)';
const open = (native: NativeHostProcess) => CanvasEngine.open(native.host(), 'canvas-a', { lease: native.lease, initial: createDocument('document-a'), sessionId: 'session-a' });
const io = (engine: CanvasEngine, submit = (command: never) => engine.submit(command)) => ({ submit, head: () => engine.head, committed: (id: string) => engine.committedEvent(id), committedWithPrefix: (prefix: string) => engine.committedEventsWithPrefix(prefix) });
const input = (html: string, title?: string) => ({ importId: 'screen-a', html, ...(title ? { title } : {}), actorId: 'legacy-import' });
const refused = (error: { code?: string }) => error.code === 'import_conflict';
type Result = { branchId: string; nodeId: string; revision: string; label: string; duplicate: boolean };

test('I5: an identical retry of a completed import resumes with its original acknowledgments and commits nothing', { skip }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await open(native);
    const first = await importLegacyHtml(io(engine), input('<h1>A</h1>', 'A')) as Result;
    const seq = engine.lastSeq;
    const again = await importLegacyHtml(io(engine), input('<h1>A</h1>', 'A')) as Result;
    assert.deepEqual(again, { ...first, duplicate: true }); assert.equal(engine.lastSeq, seq);
    await native.replaceLease();
    const reopened = await open(native);
    assert.deepEqual(await importLegacyHtml(io(reopened), input('<h1>A</h1>', 'A')), { ...first, duplicate: true });
    assert.equal(reopened.lastSeq, seq);
  } finally { native.close(); }
});

test('I5: the same import ID with different HTML or title is refused after the import completed, and nothing is committed', { skip }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await open(native);
    await importLegacyHtml(io(engine), input('<h1>A</h1>', 'A'));
    const seq = engine.lastSeq, head = engine.head;
    await assert.rejects(importLegacyHtml(io(engine), input('<h1>B</h1>', 'A')), refused);
    await assert.rejects(importLegacyHtml(io(engine), input('<h1>A</h1>', 'B')), refused);
    await assert.rejects(importLegacyHtml(io(engine), input('<h1>A</h1>')), refused);
    assert.equal(engine.lastSeq, seq); assert.deepEqual(engine.head, head);
    assert.equal(engine.state.nodes['legacy-html-screen-a'].props.html, '<h1>A</h1>');
  } finally { native.close(); }
});

test('I5: a changed retry of an interrupted import (fork committed, insert not) is refused and cannot splice other HTML into it; the identical retry finishes it', { skip }, async () => {
  const native = new NativeHostProcess(); await native.open();
  try {
    const engine = await open(native);
    let calls = 0;
    const crash = io(engine, (async (command: never) => { if (++calls === 2) throw new Error('crash between fork and insert'); return engine.submit(command); }) as never);
    await assert.rejects(importLegacyHtml(crash, input('<h1>A</h1>', 'A')), /crash between/);
    assert.equal(engine.lastSeq, 1, 'only the fork is durable');
    const forked = engine.head;
    await assert.rejects(importLegacyHtml(io(engine), input('<h1>B</h1>', 'A')), refused);
    assert.equal(engine.lastSeq, 1); assert.deepEqual(engine.head, forked);
    // Recovery between fork and insert: a fresh engine on the same journal refuses the changed retry and resumes the identical one.
    await native.replaceLease();
    const reopened = await open(native);
    assert.equal(reopened.lastSeq, 1);
    await assert.rejects(importLegacyHtml(io(reopened), input('<h1>B</h1>', 'A')), refused);
    const resumed = await importLegacyHtml(io(reopened), input('<h1>A</h1>', 'A')) as Result;
    assert.equal(resumed.duplicate, false); assert.equal(reopened.lastSeq, 2);
    assert.equal(reopened.state.nodes['legacy-html-screen-a'].props.html, '<h1>A</h1>');
  } finally { native.close(); }
});
