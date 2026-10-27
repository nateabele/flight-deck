import test from 'node:test';
import assert from 'node:assert/strict';
import { MemoryCanvasHost } from './fixtures/host.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashBytes } from '../src/host/storage.ts';
const options = (h: MemoryCanvasHost) => ({ lease: h.lease, initial: pageFixture(), sessionId: 'session-a', snapshotEvery: 1 });
async function setup() { const h = new MemoryCanvasHost(); h.seed(pageFixture()); const e = await CanvasEngine.open(h, 'canvas-a', options(h)); await e.submit(setPropsCommand(e.state, 'sidebar', { width: 210 })); return { h, e }; }
async function alter(h: MemoryCanvasHost, change: (s: any) => void) { const ref = h.bundle.snapshot!.ref; const snap = JSON.parse(new TextDecoder().decode(await h.getBlob('canvas-a', ref.hash))); change(snap); const bytes = new TextEncoder().encode(JSON.stringify(snap)); const hash = hashBytes(bytes); h.blobs.set(hash, bytes); h.bundle.snapshot!.ref = { ...ref, hash }; }
for (const [name, change] of [
    ['request index', (s: any) => { s.requests = []; }],
    ['request hash', (s: any) => { s.requests[0].requestHash = '0'.repeat(64); }],
    ['state hash', (s: any) => { s.state.nodes.sidebar.props.width = 999; }],
    ['foreign identity', (s: any) => { s.events[0].canvasId = 'other'; }],
    ['unsupported version', (s: any) => { s.engineVersion = 'future'; }],
] as const) {
    test(`recovery refuses corrupt ${name} before publication`, async () => { const { h, e } = await setup(); const before = e.state; await alter(h, change); await assert.rejects(e.recover()); assert.deepEqual(e.state, before); });
}
test('recovery rejects missing tail and does not query or execute delivery effects', async () => {
    const { h, e } = await setup();
    let effects = 0;
    h.deliveryStatus = async () => { effects++; return 'queued'; };
    await e.recover();
    assert.equal(effects, 0);
    h.bundle.lastSeq++;
    await assert.rejects(e.recover());
    assert.equal(e.lastSeq, 1);
});
