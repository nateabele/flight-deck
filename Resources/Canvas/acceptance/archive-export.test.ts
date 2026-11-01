// Fix round 1 (whole-branch review I4), storage half: the archive of a canvas whose accepted history is larger than the 4 MiB control-socket
// line is written by the streaming exporter, and it is the same bytes the in-memory export builds. The control-socket half (the CLI framing,
// --out confinement, read paging, scopes, Canvas disabled) is CanvasArchiveTransportTests in the native unit suite.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, rmSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { CanvasEngine } from '../src/engine/commit.ts';
import { createDocument } from '../src/engine/model.ts';
import type { DocumentState, EngineCommand } from '../src/engine/protocol.ts';
import { NativeHostProcess, nativeHostAvailable } from '../test/fixtures/native-host.ts';

const skip = nativeHostAvailable ? false : 'native host not built (scripts/build-canvas-native-host.sh)';
const TRANSPORT_LINE = 4_194_304;   // TimelineLimits.maximumMessageSize, the FleetLineFramer cap

test('I4: a canvas with ~7 MiB of accepted text edits has an archive larger than one transport line, and the streaming writer produces exactly the inline export', { skip, timeout: 300_000 }, async () => {
  const native = new NativeHostProcess(); await native.open();
  const dir = mkdtempSync(join(tmpdir(), 'canvas-archive-'));
  try {
    const initial = (): DocumentState => createDocument('document-a');
    const engine = await CanvasEngine.open(native.host(), 'canvas-a', { lease: native.lease, initial: initial(), sessionId: 'session-a' });
    const root = engine.state;
    await engine.submit({ eventId: 'seed', actorId: 'actor', scopeId: root.rootId, branchId: root.branchId, baseRevision: root.revision, transactionId: 'tx-seed', operations: [{ op: 'insert', parentId: root.rootId, beforeId: null, node: { id: 'note', type: 'text', props: { text: 'x' }, children: [] } }] });
    for (let n = 1; n <= 30; n++) {
      const state = engine.state;
      await engine.submit({ eventId: `edit-${n}`, actorId: 'actor', scopeId: 'note', branchId: state.branchId, baseRevision: state.revision, transactionId: `tx-${n}`, operations: [{ op: 'text', nodeId: 'note', text: `${n}:`.padEnd(128 * 1024, 'abcdefghij'[n % 10]) }] } as EngineCommand);
    }
    const inline = await native.exportInline();
    assert.ok(inline.bytes > TRANSPORT_LINE, `the premise: this archive is ${inline.bytes} bytes, more than one ${TRANSPORT_LINE}-byte transport line`);
    const out = join(dir, 'canvas.archive.json'), streamed = await native.exportToFile(out);
    assert.equal(streamed.bytes, statSync(out).size);
    assert.equal(streamed.bytes, inline.bytes, 'same length');
    assert.equal(streamed.sha256, inline.sha256, 'byte for byte the inline export');
    assert.equal(streamed.lastSeq, 31); assert.equal(streamed.events, 31);
    const archive = JSON.parse(readFileSync(out, 'utf8')) as { storageVersion: number; events: unknown[]; requests: unknown[]; blobs: Record<string, string> };
    assert.equal(archive.storageVersion, 2); assert.equal(archive.events.length, 31); assert.equal(archive.requests.length, 31);
    assert.equal(Object.keys(archive.blobs).length, streamed.blobs);
  } finally { native.close(); rmSync(dir, { recursive: true, force: true }); }
});
