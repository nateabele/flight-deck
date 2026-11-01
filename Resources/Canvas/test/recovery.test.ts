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
    ['journal digest', (s: any) => { s.journalDigest = '0'.repeat(64); }],
    ['state hash', (s: any) => { s.stateHash = '0'.repeat(64); }],
    ['materialized state', (s: any) => { s.state.nodes.sidebar.props.width = 999; }],
    ['foreign identity', (s: any) => { s.canvasId = 'other'; }],
    ['unsupported version', (s: any) => { s.engineVersion = 'future'; }],
] as const) {
    test(`recovery refuses corrupt snapshot ${name} before publication`, async () => { const { h, e } = await setup(); const before = e.state; await alter(h, change); await assert.rejects(e.recover()); assert.deepEqual(e.state, before); });
}
test('the snapshot is a compact record of the head and the journal prefix, never a copy of the journal', async () => {
    const { h } = await setup();
    const snap = JSON.parse(new TextDecoder().decode(await h.getBlob('canvas-a', h.bundle.snapshot!.ref.hash)));
    assert.equal(snap.format, 'compact-1'); assert.equal(snap.throughSeq, 1);
    assert.equal('events' in snap, false); assert.equal('requests' in snap, false);
    assert.match(snap.journalDigest, /^[a-f0-9]{64}$/);
});
test('recovery refuses a journal event that no longer matches the snapshot it was checked against', async () => {
    const { h, e } = await setup();
    (h.bundle.events[0].body as any).actorId = 'forged';
    await assert.rejects(e.recover(), /mismatch|hash|identity|differs/i);
});
test('a pre-compact snapshot that embeds the journal is not needed: recovery replays the stored journal and reaches the same head', async () => {
    const { h, e } = await setup();
    const legacy = new TextEncoder().encode(JSON.stringify({ schemaVersion: 1, engineVersion: 'canvas-engine-1', events: [], requests: [] })), hash = hashBytes(legacy);
    h.blobs.set(hash, legacy); h.bundle.snapshot = { throughSeq: 1, ref: { hash, engineVersion: 'canvas-engine-1', schemaVersion: 1 } };
    const before = e.state; await e.recover(); assert.deepEqual(e.state, before); assert.equal(e.lastSeq, 1);
});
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
test('recovery reads the journal in bounded pages and heartbeats the host after every page', async () => {
    const h = new MemoryCanvasHost(); h.seed(pageFixture());
    const e = await CanvasEngine.open(h, 'canvas-a', { ...options(h), snapshotEvery: 1000 });
    for (let n = 1; n <= 300; n++) await e.submit({ ...setPropsCommand(e.state, 'sidebar', { width: n }), eventId: `w-${n}`, transactionId: `tx-${n}` });
    h.pageRequests.length = 0; h.progressCalls.length = 0;
    const reopened = await CanvasEngine.open(h, 'canvas-a', { ...options(h), snapshotEvery: 1000 });
    assert.equal(reopened.lastSeq, 300);
    assert.deepEqual(h.pageRequests, [0, 128, 256], 'three pages of at most 128 events');
    assert.deepEqual(h.progressCalls.slice(-3), [128, 256, 300], 'a heartbeat after each page, carrying the sequence reached');
});
test('the host can stop a recovery between batches: a refused heartbeat aborts it, later pages are never read, and nothing is published', async () => {
    const h = new MemoryCanvasHost(); h.seed(pageFixture());
    const e = await CanvasEngine.open(h, 'canvas-a', { ...options(h), snapshotEvery: 1000 });
    for (let n = 1; n <= 300; n++) await e.submit({ ...setPropsCommand(e.state, 'sidebar', { width: n }), eventId: `w-${n}`, transactionId: `tx-${n}` });
    const before = e.state;
    h.pageRequests.length = 0;
    h.progress = async () => { throw new Error('revoked_engine'); };
    await assert.rejects(e.recover(), /revoked_engine/);
    assert.deepEqual(h.pageRequests, [0], 'the revoked lease stopped replay after the first batch');
    assert.deepEqual(e.state, before); assert.equal(e.lastSeq, 300);
});
