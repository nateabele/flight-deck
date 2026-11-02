import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createCanvasHost } from '../src/host/bridge.ts';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture } from './fixtures/page.ts';
import { appendRequestSchema } from '../src/engine/protocol.ts';
const fixture = () => appendRequestSchema.parse(JSON.parse(readFileSync(new URL('./fixtures/native-append-v1.json', import.meta.url), 'utf8')));
test('native envelope fixture, missing refs, hash mismatch, identity, dedup-before-CAS', async () => {
    const host = new MemoryCanvasHost();
    host.seed(pageFixture());
    const r = fixture();
    await assert.rejects(host.append({ ...r, blobRefs: ['0'.repeat(64)] }));
    assert.equal(host.bundle.lastSeq, 0);
    await assert.rejects(host.append({ ...r, requestHash: '0'.repeat(64) }));
    await assert.rejects(host.append({ ...r, canvasId: 'foreign' }));
    const ack = await host.append(r);
    assert.deepEqual(await host.append({ ...r, expectedSeq: 999 }), { ...ack, duplicate: true });
    host.enabled = false;
    await assert.rejects(host.append(r));
});
test('bridge binds native-issued lease and canvas, validates replies and versions transport', async () => {
    const messages: unknown[] = [];
    const r = fixture();
    const host = createCanvasHost('canvas-a', r.lease, async (m) => { messages.push(m); return { firstSeq: 1, lastSeq: 1, duplicate: false }; });
    await host.append(r);
    assert.equal((messages[0] as {
        transportVersion: number;
    }).transportVersion, 1);
    await assert.rejects(host.append({ ...r, canvasId: 'other' }));
    await assert.rejects(host.append({ ...r, lease: { ...r.lease, generation: '2' } }));
    assert.equal(messages.length, 1);
    await assert.rejects(host.load('canvas-a', r.lease));
    await assert.rejects(host.getBlob('canvas-a', '../escape'));
});
