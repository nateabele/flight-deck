import { test, expect, type Page } from '@playwright/test';
import { build } from 'esbuild';
import { readFile } from 'node:fs/promises';
import { swiftProject } from '../test/fixtures/project.ts';
import { generateStages } from '../src/stream/compact.ts';
const transport = await build({ entryPoints: ['browser/native-fixture.ts'], bundle: true, write: false, format: 'iife' });
const files = JSON.parse(await readFile('production/manifest.json', 'utf8')).files;
const resourceBytes = Object.fromEntries(await Promise.all(Object.keys(files).map(async file => [file, (await readFile('production/' + file)).toString('base64')])));
async function boot(page: Page) {
  await page.addInitScript({ content: `if(window===top){window.testResourceBytes=${JSON.stringify(resourceBytes)};${transport.outputFiles[0].text}}` });
  await page.goto('/production/index.html');
  await page.evaluate(async () => { await (window as any).flightdeckCanvas.boot({ canvasId: 'canvas-a', documentId: 'document-a', sessionId: 'session-a', lease: (window as any).testHost.lease }); });
}
const b64 = (text: string | Uint8Array) => Buffer.from(text).toString('base64');
type Reply = { stream: string; seq: number; state: string; pending: number; counts: Record<string, number>; lines: string[]; engine: { revision: string; lastSeq: number }; refusal?: { code: string; message: string } };
// Each stream numbers its own chunks from 1.
const seqs = new Map<string, number>();
const next = (id: string) => { seqs.set(id, (seqs.get(id) ?? 0) + 1); return seqs.get(id)!; };
async function stream(page: Page, id: string, fields: Record<string, unknown>): Promise<Reply> {
  return page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.stream(JSON.stringify(input))), { v: 1, stream: id, seq: next(id), ...fields });
}
const lines = (reply: Reply) => reply.lines.map(l => JSON.parse(l));
const record = (id: string, text: string) => JSON.stringify({ id, ops: [{ op: 'add', to: 'root', id: `n-${id}`, type: 'Text', props: { text } }] });
const apply = (page: Page, command: unknown) => page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.apply(JSON.stringify(input))), command);
test.beforeEach(() => { seqs.clear(); });

test('each streamed record is durable and visible before the stream ends; a partial record waits', async ({ page }) => {
  await boot(page);
  const text = new TextEncoder().encode(record('a', 'one') + '\n' + record('b', 'two ✓ 😀') + '\n' + record('c', 'three'));
  const cut = text.length - 10;
  const first = await stream(page, 's1', { data: b64(text.slice(0, cut)) });
  expect(lines(first).map(l => l.status)).toEqual(['committed', 'committed']);
  // Visible now, while the stream is still open and record c is incomplete.
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=n-a]')).toHaveText('one');
  await expect(preview.locator('[data-node-id=n-b]')).toHaveText('two ✓ 😀');
  await expect(preview.locator('[data-node-id=n-c]')).toHaveCount(0);
  expect(first.engine.lastSeq).toBe(2);
  const second = await stream(page, 's1', { data: b64(text.slice(cut)) });
  expect(lines(second)).toEqual([]);                      // no newline yet: still not a record
  const end = await stream(page, 's1', { end: true });
  expect(lines(end).map(l => `${l.status}:${l.code}`)).toEqual(['rejected:incomplete']);
  await expect(preview.locator('[data-node-id=n-c]')).toHaveCount(0);
  expect(end.state).toBe('closed');
});
test('a multi-byte character split across chunks renders intact', async ({ page }) => {
  await boot(page);
  const bytes = new TextEncoder().encode(record('u', 'é 😀 日本') + '\n');
  const emoji = bytes.indexOf(0xf0);
  const a = await stream(page, 's2', { data: b64(bytes.slice(0, emoji + 2)) });
  expect(lines(a)).toEqual([]);
  const b = await stream(page, 's2', { data: b64(bytes.slice(emoji + 2)) });
  expect(lines(b).map(l => l.status)).toEqual(['committed']);
  await expect(page.frameLocator('iframe').locator('[data-node-id=n-u]')).toHaveText('é 😀 日本');
});
test('a malformed or refused record is reported and the valid records around it still render', async ({ page }) => {
  await boot(page);
  const bad = JSON.stringify({ id: 'bad', ops: [{ op: 'set', id: 'ghost', props: { a: 1 } }] });
  const out = await stream(page, 's3', { data: b64([record('a', 'one'), '{broken', bad, record('b', 'two')].join('\n') + '\n') });
  expect(lines(out).map(l => `${l.status}:${l.code ?? ''}`)).toEqual(['committed:', 'rejected:invalid_json', 'refused:scope', 'committed:']);
  expect(out.counts).toMatchObject({ committed: 2, rejected: 1, refused: 1 });
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=n-a]')).toHaveText('one'); await expect(preview.locator('[data-node-id=n-b]')).toHaveText('two');
  expect(out.state).toBe('open');
});
test('a concurrent edit makes the stream refuse and halt; a resync resends with the same record ID', async ({ page }) => {
  await boot(page);
  await stream(page, 's4', { data: b64(record('a', 'one') + '\n') });
  const info = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state);
  await apply(page, { eventId: 'other', actorId: 'other', transactionId: 'other', branchId: 'main', baseRevision: info.revision, scopeId: 'root', operations: [{ op: 'setProps', nodeId: 'n-a', set: { text: 'changed elsewhere' }, unset: [] }] });
  const out = await stream(page, 's4', { data: b64(record('b', 'two') + '\n' + record('c', 'three') + '\n') });
  expect(lines(out).map(l => `${l.status}:${l.code}`)).toEqual(['refused:stale', 'halted:stream_halted']);
  expect(out.state).toBe('halted');
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=n-a]')).toHaveText('changed elsewhere'); await expect(preview.locator('[data-node-id=n-b]')).toHaveCount(0);
  const fresh = await stream(page, 's5', { data: b64(record('b', 'two') + '\n') });
  expect(lines(fresh).map(l => l.status)).toEqual(['committed']);
  await expect(preview.locator('[data-node-id=n-b]')).toHaveText('two');
});
test('a lost acknowledgment halts the stream and the same record ID returns the original ack on retry', async ({ page }) => {
  await boot(page);
  await page.evaluate(() => { (window as any).testHost.loseAck = true; });
  const lost = await stream(page, 's6', { data: b64(record('a', 'one') + '\n') });
  expect(lines(lost)[0].status).toBe('refused'); expect(lost.state).toBe('halted');
  const retry = await stream(page, 's7', { data: b64(record('a', 'one') + '\n' + record('b', 'two') + '\n') });
  expect(lines(retry).map(l => [l.status, l.duplicate])).toEqual([['committed', true], ['committed', false]]);
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=n-a]')).toHaveText('one'); await expect(preview.locator('[data-node-id=n-a]')).toHaveCount(1);
  await expect(preview.locator('[data-node-id=n-b]')).toHaveText('two');
});
test('an abort discards the partial record, a gap in sequence is refused, and a repeated chunk replays its reply', async ({ page }) => {
  await boot(page);
  const first = await stream(page, 's8', { data: b64(record('a', 'one') + '\n' + record('b', 'two').slice(0, 20)) });
  const again = await page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.stream(JSON.stringify(input))), { v: 1, stream: 's8', seq: seqs.get('s8'), data: b64(record('a', 'one') + '\n' + record('b', 'two').slice(0, 20)) });
  expect(again).toEqual(first);
  expect((await page.evaluate(async input => JSON.parse(await (window as any).flightdeckCanvas.stream(JSON.stringify(input))), { v: 1, stream: 's8', seq: seqs.get('s8')! + 5, end: true })).refusal.code).toBe('stream_sequence');
  const abort = await stream(page, 's8', { abort: true });
  expect(abort.state).toBe('closed');
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=n-a]')).toHaveText('one'); await expect(preview.locator('[data-node-id=n-b]')).toHaveCount(0);
  expect((await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).lastSeq))).toBe(1);
});
test('backpressure: a bounded batch per call, pending work blocks new input, and drain finishes in order', async ({ page }) => {
  await boot(page);
  const many = Array.from({ length: 20 }, (_, i) => record(`r${i}`, `t${i}`)).join('\n') + '\n';
  const first = await stream(page, 's9', { data: b64(many) });
  expect(lines(first)).toHaveLength(8); expect(first.pending).toBe(12);
  const blocked = await stream(page, 's9', { data: b64(record('late', 'x') + '\n') });
  expect(blocked.refusal?.code).toBe('stream_backpressure');
  seqs.set('s9', seqs.get('s9')! - 1);                    // a refused chunk does not consume its sequence number
  let reply = first;
  while (reply.pending > 0) reply = await stream(page, 's9', { drain: true });
  const children = await page.evaluate(() => JSON.parse((window as any).flightdeckCanvas.inspect()).state.nodes.root.children);
  expect(children).toEqual(Array.from({ length: 20 }, (_, i) => `n-r${i}`));
  await expect(page.frameLocator('iframe').locator('[data-node-id=n-r19]')).toHaveText('t19');
});
test('three-stage records render as skeleton, content, then polish', async ({ page }) => {
  await boot(page);
  const tree = { id: 'win', type: 'VStack', props: { gap: 8, appearance: 'dark' }, kids: [{ id: 'title', type: 'Text', props: { text: 'Settings', style: 'title' } }, { id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } }] };
  const stages = generateStages(tree, { parent: 'root', prefix: 'g' });
  const preview = page.frameLocator('iframe');
  await stream(page, 's10', { data: b64(stages.skeleton.map(r => JSON.stringify(r)).join('\n') + '\n') });
  await expect(preview.locator('[data-node-id=win]')).toBeAttached(); await expect(preview.locator('[data-node-id=save]')).toHaveCount(0);
  await stream(page, 's10', { data: b64(stages.content.map(r => JSON.stringify(r)).join('\n') + '\n') });
  await expect(preview.locator('[data-node-id=save]')).toHaveText('Save');
  await expect(preview.locator('[data-node-id=save]')).not.toHaveAttribute('data-kit-role', 'default');
  await stream(page, 's10', { data: b64(stages.polish.map(r => JSON.stringify(r)).join('\n') + '\n') });
  await expect(preview.locator('[data-node-id=save]')).toHaveAttribute('data-kit-role', 'default');
  await expect(preview.locator('[data-node-id=win]')).toHaveAttribute('data-kit-appearance', 'dark');
});
test('one stages record renders as skeleton, content, then polish, each its own committed transaction', async ({ page }) => {
  await boot(page);
  const tree = { id: 'win', type: 'VStack', props: { gap: 8, appearance: 'dark' }, kids: [{ id: 'title', type: 'Text', props: { text: 'Settings', style: 'title' } }, { id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } }] };
  const out = await stream(page, 's12', { data: b64(JSON.stringify({ id: 'screen', stages: { to: 'root', tree } }) + '\n') });
  expect(lines(out).map(l => l.stage)).toEqual(['skeleton', 'content', 'polish']);
  expect(lines(out).every(l => l.status === 'committed')).toBe(true);
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-node-id=save]')).toHaveAttribute('data-kit-role', 'default');
  await expect(preview.locator('[data-node-id=win]')).toHaveAttribute('data-kit-appearance', 'dark');
  expect(out.engine.lastSeq).toBe(4);                     // the intent binding plus three staged records
});
test('discovery reads through the bounded host, never executes, and a native recipe renders', async ({ page }) => {
  await boot(page);
  await page.evaluate(files => (window as any).setProject(files), swiftProject);
  const discovered = await apply(page, { kind: 'project.discover' });
  expect(discovered.platform).toBe('native'); expect(discovered.compact).toContain('SettingsPane');
  const recipe = await apply(page, { kind: 'project.recipe', name: 'SettingsPane', prefix: 'pane' });
  const out = await stream(page, 's11', { data: b64(JSON.stringify({ id: 'native-1', ops: [{ op: 'add', to: 'root', ...recipe.node }] }) + '\n') });
  expect(lines(out)[0].status).toBe('committed');
  const preview = page.frameLocator('iframe');
  await expect(preview.locator('[data-kit-type=Toggle]')).toHaveCount(1); await expect(preview.getByText('Notifications')).toBeVisible();
  const selected = await apply(page, { kind: 'project.adapter', adapter: 'native-recipes', manifestHash: discovered.hash });
  expect(selected.label).toContain('not native execution');
  await expect(page.locator('#status')).toContainText('not native execution');
  // Real project code needs an installed isolated adapter. This build installs none.
  const refused = await apply(page, { kind: 'project.adapter', adapter: 'isolated-web', manifestHash: discovered.hash, confirm: true });
  expect(refused.refusal.code).toBe('adapter_unavailable');
});
test('a refusal from the native project reader is reported, not treated as an empty project', async ({ page }) => {
  await boot(page);
  await page.evaluate(() => { (window as any).testProject = { reader: { async list() { throw Object.assign(new Error('The originating tab no longer belongs to this canvas\'s project.'), { code: 'project_foreign' }); }, async read() { throw new Error('unused'); } } }; });
  const out = await apply(page, { kind: 'project.discover' });
  expect(out.refusal.code).toBe('project_foreign');
});
