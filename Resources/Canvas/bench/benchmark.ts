import { readFile, writeFile } from 'node:fs/promises';
import { performance } from 'node:perf_hooks';
import { CanvasEngine } from '../src/engine/commit.ts';
import { hashScope } from '../src/engine/hash.ts';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import type { Command, DocumentState, EngineCommand } from '../src/engine/protocol.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { discoverProject } from '../src/project/discover.ts';
import { compactManifest, queryTokens } from '../src/project/manifest.ts';
import { StreamSession, engineBind } from '../src/stream/producer.ts';
import { expandRecord, expandStagesRecord, generateStages } from '../src/stream/compact.ts';
import type { CompactRecord } from '../src/stream/compact.ts';
import { MemoryCanvasHost } from '../test/fixtures/host.ts';
import { memoryProject, webProject } from '../test/fixtures/project.ts';
import { applyPatch, legacyHtml, minimalPatch } from './legacy.ts';
import type { Patch } from './legacy.ts';
import { workloads } from './workloads.ts';
// Offline payload benchmark for registered workloads (benchmark-protocol.md). It compares what
// a producer must EMIT, with equal final output, for the legacy Visual Companion (an efficient
// Edit-tool patch, and a full rewrite shown only as a reference) against the canvas (compact
// records, and the verbose engine command). Token figures are estimates from the emitted text,
// not model usage. There is no model in this loop and no rendering: it measures payloads,
// in-process commit time and read counts. It does not measure latency to a visible frame,
// model time, or WebKit.
const enc = new TextEncoder();
const bytes = (text: string) => enc.encode(text).length;
// Two crude estimators, deliberately labeled as such: bytes/4, and word/number/punctuation pieces.
const estimate = (text: string) => ({ bytes: bytes(text), tokensBytes4: Math.ceil(bytes(text) / 4), tokensPieces: text.match(/[A-Za-z]+|\d+|[^\sA-Za-z\d]/g)?.length ?? 0 });
const FILE = '/work/mockups/screen.html', CANVAS = '123e4567-e89b-12d3-a456-426614174000';
const streamCall = (body: string) => `flightdeck canvas stream ${CANVAS} <<'EOF'\n${body}\nEOF`;
const applyCall = (json: string) => `flightdeck canvas apply ${CANVAS} '${json}'`;
const patchCall = (p: Patch) => JSON.stringify({ file_path: FILE, ...p });
const context = (s: DocumentState) => ({ actorId: 'producer', scopeId: s.rootId, branchId: s.branchId, baseRevision: s.revision });
const percentile = (values: number[], q: number) => [...values].sort((a, b) => a - b)[Math.min(values.length - 1, Math.ceil(q * values.length) - 1)];
async function instructionBytes(path: string) { try { return (await readFile(path)).length; } catch { return null; } }

async function runWorkload(w: (typeof workloads)[number]) {
  const root = w.tree.id;
  const createRecord: CompactRecord = { id: 'create', ops: [{ op: 'add', to: 'root', ...w.tree }] };
  const createCommand = expandRecord(createRecord, context(createDocument('bench')));
  let direct = reduce(createDocument('bench'), createCommand);
  createRenderPlan(direct);                                    // the workload is a valid, renderable kit document
  // The canvas path runs through the real engine and stream session.
  const host = new MemoryCanvasHost(), initial = createDocument('document-a');
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', snapshotEvery: 1000 });
  const session = new StreamSession({ head: () => engine.head, committed: id => engine.committedEvent(id), bind: engineBind(engine),
    async commit(command) { const ack = await engine.submit(command as EngineCommand); return { ...ack, revision: engine.head.revision }; } });
  const write = async (record: CompactRecord) => {
    const started = performance.now();
    const reply = await session.write(enc.encode(JSON.stringify(record) + '\n'));
    const ms = performance.now() - started;
    if (reply.results[0]?.status !== 'committed') throw new Error(`${record.id} was not committed: ${JSON.stringify(reply.results)}`);
    return ms;
  };
  const commitMs = [await write(createRecord)];
  let html = legacyHtml(direct, root);
  const legacyCreate = JSON.stringify({ file_path: FILE, content: html });
  const staged = generateStages(w.tree, { parent: 'root', prefix: 'stage' });
  const stagedRecords = [...staged.skeleton, ...staged.content, ...staged.polish];
  // The staged stream reaches the same tree as one pass (the document, not its history, is compared).
  let stagedState = createDocument('bench'); for (const r of stagedRecords) stagedState = reduce(stagedState, expandRecord(r, context(stagedState)));
  // The same screen as ONE `stages` record: emitted once, committed as the same small staged records.
  const stagesLine = { id: 'create', stages: { to: 'root', tree: w.tree } };
  let viaRecord = createDocument('bench'); for (const { record } of expandStagesRecord(stagesLine)) viaRecord = reduce(viaRecord, expandRecord(record, context(viaRecord)));
  const creation = {
    legacyHtmlOnlyCreate: estimate(legacyCreate),
    canvasOnePassCompact: estimate(streamCall(JSON.stringify(createRecord))),
    canvasOnePassVerbose: estimate(applyCall(JSON.stringify(createCommand))),
    canvasStagesRecord: { ...estimate(streamCall(JSON.stringify(stagesLine))), records: stagedRecords.length, sameTreeAsOnePass: hashScope(viaRecord, root) === hashScope(direct, root) },
    canvasThreeStageHandWritten: { ...estimate(streamCall(stagedRecords.map(r => JSON.stringify(r)).join('\n'))), records: stagedRecords.length, perStage: { skeleton: staged.skeleton.length, content: staged.content.length, polish: staged.polish.length }, sameTreeAsOnePass: hashScope(stagedState, root) === hashScope(direct, root) },
  };
  const edits = [];
  let legacyText = html;
  for (const edit of w.edits) {
    const before = direct;
    const command: Command = expandRecord(edit.record, context(before));
    direct = reduce(before, command);
    const after = legacyHtml(direct, root);
    const single = minimalPatch(legacyText, after);
    let patches = [single];
    // A move may be cheaper as delete-then-insert than as one span covering both positions.
    if (edit.record.ops.some(op => op.op === 'move')) {
      const moved = edit.record.ops.find(op => op.op === 'move')!;
      if (moved.op === 'move') {
        const without = reduce(before, { ...context(before), eventId: 'mid', transactionId: 'mid', scopeId: before.rootId, operations: [{ op: 'remove', nodeId: moved.id }] });
        const mid = legacyHtml(without, root), pair = [minimalPatch(legacyText, mid), minimalPatch(mid, after)];
        if (pair.reduce((n, p) => n + bytes(patchCall(p)), 0) < bytes(patchCall(single))) patches = pair;
      }
    }
    let patched = legacyText; for (const p of patches) patched = applyPatch(patched, p);
    if (patched !== after) throw new Error(`legacy patch for "${edit.name}" does not reproduce the target HTML\n${JSON.stringify(patches)}\n--- patched\n${patched}\n--- after\n${after}`);
    legacyText = after;
    commitMs.push(await write(edit.record));
    const compact = streamCall(JSON.stringify(edit.record)), verbose = applyCall(JSON.stringify(command));
    const patchPayload = patches.map(patchCall).join('\n'), full = JSON.stringify({ file_path: FILE, content: after });
    edits.push({ edit: edit.name, legacyPatch: { ...estimate(patchPayload), calls: patches.length }, legacyFullRewrite: estimate(full), canvasCompact: estimate(compact), canvasCompactRecordOnly: estimate(JSON.stringify(edit.record)), canvasVerbose: estimate(verbose) });
  }
  const sum = (key: 'legacyPatch' | 'legacyFullRewrite' | 'canvasCompact' | 'canvasCompactRecordOnly' | 'canvasVerbose') => ({ bytes: edits.reduce((n, e) => n + e[key].bytes, 0), tokensBytes4: edits.reduce((n, e) => n + e[key].tokensBytes4, 0), tokensPieces: edits.reduce((n, e) => n + e[key].tokensPieces, 0) });
  const totals = { legacyPatch: sum('legacyPatch'), legacyFullRewrite: sum('legacyFullRewrite'), canvasCompact: sum('canvasCompact'), canvasCompactRecordOnly: sum('canvasCompactRecordOnly'), canvasVerbose: sum('canvasVerbose') };
  // One stream call carrying all ten records pays its wrapper once.
  const batched = estimate(streamCall(w.edits.map(e => JSON.stringify(e.record)).join('\n')));
  const reduction = (a: { tokensPieces: number; bytes: number }, b: { tokensPieces: number; bytes: number }) => ({ bytes: +(100 * (1 - a.bytes / b.bytes)).toFixed(1), tokensPieces: +(100 * (1 - a.tokensPieces / b.tokensPieces)).toFixed(1) });
  return {
    workload: w.name, description: w.description, creation, edits, totals, canvasCompactBatchedOneCall: batched,
    reductionVsLegacyPatch: { perCallCompact: reduction(totals.canvasCompact, totals.legacyPatch), batchedCompact: reduction(batched, totals.legacyPatch), verbose: reduction(totals.canvasVerbose, totals.legacyPatch) },
    reductionVsFullRewriteReferenceOnly: reduction(totals.canvasCompact, totals.legacyFullRewrite),
    editsWhereCanvasCostsMoreThanLegacyPatch: edits.filter(e => e.canvasCompact.bytes > e.legacyPatch.bytes).map(e => e.edit),
    equalOutput: {
      canvasFinalTreeEqualsDirectReduce: hashScope(engine.state, root) === hashScope(direct, root),
      legacyPatchesReproduceTargetHtml: legacyText === legacyHtml(direct, root), committedRecords: engine.lastSeq,
      note: 'Offline: both methods end at the same semantic document. Preserving a dirty local value across the default-change edit is a renderer capability verified in the browser tests; a legacy reload does not preserve it. No rendered-quality comparison was run.',
    },
    inProcessCommitMs: { samples: commitMs.length, p50: +percentile(commitMs, 0.5).toFixed(2), p95: +percentile(commitMs, 0.95).toFixed(2), note: 'validate + commit through an in-memory host; no native storage, no render, not the 100 ms visible-update target' },
  };
}
async function firstUse() {
  const root = new URL('../../CanvasSkill/', import.meta.url);
  const skill = ['SKILL.md', 'references/commands.md', 'references/kit.md'];
  const sizes = await Promise.all(skill.map(async f => (await readFile(new URL(f, root))).length));
  const legacy = await instructionBytes('/Users/me/.codex/plugins/cache/openai-curated/superpowers/d416fd5a/skills/brainstorming/visual-companion.md');
  const project = memoryProject(webProject);
  const t0 = performance.now(); const cold = await discoverProject(project.reader); const coldMs = performance.now() - t0;
  const t1 = performance.now(); const warm = await discoverProject(project.reader, { previous: cold.manifest }); const warmMs = performance.now() - t1;
  const compact = compactManifest(cold.manifest), tokens = JSON.stringify(queryTokens(cold.manifest, { prefix: 'color' }));
  return {
    instructionText: { canvasSkillPlusCommandsPlusKit: { files: skill, bytes: sizes.reduce((a, b) => a + b, 0) }, legacyVisualCompanionGuide: legacy === null ? 'not available on this machine' : { bytes: legacy },
      note: 'Read once per session (first use). The legacy figure is its guide only; the canvas figure is the create/edit subset, without the checkpoint and comment references.' },
    projectManifest: { compact: estimate(compact), tokenQuery: estimate(tokens), fullManifestJson: estimate(JSON.stringify(cold.manifest)), note: 'Paid once on first use. Both methods are given the same token manifest by the protocol; later edits add nothing.' },
    discovery: { cold: { ms: +coldMs.toFixed(2), ...cold.stats }, warm: { ms: +warmMs.toFixed(2), ...warm.stats }, note: 'In-memory reader: no native IPC or disk. Counts are exact; milliseconds are not a WebKit measurement.' },
  };
}
const results = { generatedBy: 'bench/benchmark.ts', date: new Date().toISOString().slice(0, 10), estimators: 'tokensBytes4 = ceil(utf8 bytes / 4); tokensPieces = count of words, digit runs and punctuation marks. Both are estimates of emitted text, not model usage.',
  legacyComparator: 'Efficient single Edit-tool patch against a modeled one-element-per-line HTML file; full rewrite is reference only', firstUse: await firstUse(), workloads: await Promise.all(workloads.map(runWorkload)) };
const text = JSON.stringify(results, null, 2) + '\n';
if (process.argv.includes('--write')) await writeFile(new URL('./results.json', import.meta.url), text); else process.stdout.write(text);
