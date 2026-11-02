// What one edit and one recovery cost at a given document size, through the real engine and an in-memory host.
//   NODES=100,1000 EVENTS=300,1510 [SEALED=1] [TIMINGS=1] npm run bench:recovery
// SEALED=1 models native's seal (a snapshot every 100 events, reported as sealed on load), so recovery starts from the last snapshot; without it
// recovery replays the whole journal. TIMINGS=1 prints where a recovery's time went. Results and the baseline are in the performance round report.
const R = new URL('..', import.meta.url).pathname.replace(/\/$/, '');
const { MemoryCanvasHost } = await import(`${R}/test/fixtures/host.ts`);
const { setPropsCommand } = await import(`${R}/test/fixtures/page.ts`);
const { CanvasEngine } = await import(`${R}/src/engine/commit.ts`);
const { createDocument, validateDocument } = await import(`${R}/src/engine/model.ts`);
const { hashScope } = await import(`${R}/src/engine/hash.ts`);
const { documentSchema } = await import(`${R}/src/engine/protocol.ts`);

function bigDoc(n: number) {
  const s = createDocument('document-a');
  const nodes: Record<string, any> = { page: { id: 'page', type: 'VStack', props: {}, children: [] } };
  // 20 groups of n/20 leaves, depth 3
  const groups = 20;
  for (let g = 0; g < groups; g++) {
    const gid = `g${g}`; nodes[gid] = { id: gid, type: 'VStack', props: { gap: 4 }, children: [] }; nodes.page.children.push(gid);
    for (let i = 0; i < n / groups - 1; i++) { const id = `n${g}_${i}`; nodes[id] = { id, type: 'text', props: { text: `Item ${g}.${i}` }, children: [] }; nodes[gid].children.push(id); }
  }
  return { ...s, rootId: 'page', nodes };
}
const t = (f: () => void, reps = 20) => { const a = performance.now(); for (let i = 0; i < reps; i++) f(); return (performance.now() - a) / reps; };

for (const n of (process.env.NODES ?? "100,1000").split(",").map(Number)) {
  const doc = bigDoc(n);
  console.log(`--- ${Object.keys(doc.nodes).length} nodes: per-call ms`);
  console.log(' validateDocument', t(() => validateDocument(doc)).toFixed(2));
  console.log(' documentSchema.parse(structuredClone)', t(() => documentSchema.parse(structuredClone(doc))).toFixed(2));
  console.log(' hashScope', t(() => hashScope(doc, doc.rootId)).toFixed(2));

  for (const events of (process.env.EVENTS ?? "300").split(",").map(Number)) {
    const h = new MemoryCanvasHost(); h.seed(doc);
    // SEALED=1: native seals every snapshot (modelled by the host), written every 100 events, so recovery starts from the last one.
    h.sealSnapshots = process.env.SEALED === '1';
    const opts = { lease: h.lease, initial: doc, sessionId: 'session-a', snapshotEvery: h.sealSnapshots ? 100 : 1000000 };
    const e = await CanvasEngine.open(h, 'canvas-a', opts);
    const a0 = performance.now();
    for (let i = 0; i < events; i++) { const c = setPropsCommand({ branchId: e.head.branchId, revision: e.head.revision } as any, 'n0_0', { text: `v${i}` }); c.eventId = `ev${i}`; c.transactionId = `tx${i}`; await e.submit(c); }
    const submitMs = (performance.now() - a0) / events;
    const a = performance.now(); await e.recover(); const rec = performance.now() - a;
    const status = e.recoveryStatus;
    console.log(` ${events} events${h.sealSnapshots ? ' (sealed snapshots)' : ''}: submit ${submitMs.toFixed(1)} ms/event, recover ${rec.toFixed(0)} ms (${(rec / events).toFixed(1)} ms/event)${status ? ` [${status.mode}: absorbed ${status.absorbed}, reduced ${status.reduced}]` : ''}`);
    if (process.env.TIMINGS === '1' && e.recoveryTimings) console.log('   recovery timings ms', JSON.stringify(Object.fromEntries(Object.entries(e.recoveryTimings).map(([k, v]) => [k, Math.round(v as number)]))));
  }
}
