import test from 'node:test';
import assert from 'node:assert/strict';
import { discoverProject } from '../src/project/discover.ts';
import { compactManifest, queryComponent, queryTokens, manifestSchema, recipeTemplate, kitTokenProps } from '../src/project/manifest.ts';
import { catalog, canonicalType } from '../src/kit/catalog.ts';
import { createRenderPlan } from '../src/renderer/plan.ts';
import { createDocument } from '../src/engine/model.ts';
import { reduce } from '../src/engine/reduce.ts';
import { expandRecord } from '../src/stream/compact.ts';
import { hashBytes } from '../src/host/storage.ts';
import { memoryProject, webProject, swiftProject } from './fixtures/project.ts';
import type { Files } from './fixtures/project.ts';

test('discovery lists and reads bounded files only: it never executes or installs, and skips dependency and build folders', async () => {
  const { reader, log } = memoryProject(webProject);
  const { manifest, stats } = await discoverProject(reader);
  assert.ok(log.every(l => l.startsWith('list ') || l.startsWith('read ')), 'only list and read');
  assert.ok(!log.some(l => /node_modules|dist|\.env|tailwind|\.ts$/.test(l.replace(/\.tsx$/, ''))), 'no dependency, build, secret or code-config path was touched: ' + log.join(', '));
  assert.equal(manifest.platform, 'web');
  assert.deepEqual(manifest.frameworks, ['react', 'svelte', 'vue']);
  assert.ok(manifest.diagnostics.some(d => d.code === 'not_executed' && d.path === 'tailwind.config.js'), 'dynamic config is reported, never evaluated');
  assert.equal(stats.read, 10);
  assert.doesNotThrow(() => manifestSchema.parse(manifest));
});
test('tokens come from CSS custom properties and JSON design tokens, with scope and provenance', async () => {
  const { manifest } = await discoverProject(memoryProject(webProject).reader);
  const token = (name: string, scope?: string) => manifest.tokens.find(t => t.name === name && t.scope === scope);
  assert.deepEqual([token('color-primary')?.value, token('color-primary')?.kind, token('color-primary')?.path], ['#0a84ff', 'color', 'src/theme.css']);
  assert.equal(token('space-2')?.kind, 'dimension'); assert.equal(token('font-body')?.kind, 'font');
  assert.equal(token('color-surface')?.value, 'rgb(246,246,246)');
  assert.equal(token('color-surface', '[data-theme="dark"]')?.value, '#1e1e1e');
  assert.ok(!manifest.tokens.some(t => t.name === 'local'), 'component-local custom properties are not design tokens');
  assert.equal(token('color.accent')?.value, '#ff375f'); assert.equal(token('color.text')?.value, '#202020'); assert.equal(token('radius.md')?.kind, 'dimension');
});
test('components carry framework, path and typed props', async () => {
  const { manifest } = await discoverProject(memoryProject(webProject).reader);
  assert.deepEqual(manifest.components.map(c => c.name).sort(), ['Button', 'Chip', 'MetricCard', 'Nav']);
  const props = (name: string) => manifest.components.find(c => c.name === name)!.props.map(p => `${p.name}${p.optional ? '?' : ''}:${p.type}`);
  assert.deepEqual(props('Button'), ['label:string', 'variant?:"primary" | "ghost"', 'onClick?:() => void']);
  assert.deepEqual(props('MetricCard'), ['title:string', 'value:number', 'trend?:"up" | "down"']);
  assert.deepEqual(props('Nav'), ['items:string[]', 'active?:string']);
  assert.deepEqual(props('Chip'), ['text:unknown', 'tone?:unknown']);
  assert.deepEqual(manifest.components.find(c => c.name === 'Nav')!.framework, 'vue');
});
test('assets record kind, size and a content hash; provenance hashes match the bytes read', async () => {
  const { manifest } = await discoverProject(memoryProject(webProject).reader);
  assert.deepEqual(manifest.assets.map(a => `${a.kind}:${a.path}`), ['font:public/fonts/Inter.woff2', 'image:public/hero.png', 'image:public/logo.svg']);
  const logo = manifest.assets.find(a => a.path === 'public/logo.svg')!;
  assert.equal(logo.sha256, hashBytes(new TextEncoder().encode(webProject['public/logo.svg'] as string)));
  const theme = manifest.files.find(f => f.path === 'src/theme.css')!;
  assert.equal(theme.sha256, hashBytes(new TextEncoder().encode(webProject['src/theme.css'] as string)));
  assert.ok(manifest.files.every(f => f.bytes > 0 && /^[0-9a-f]{64}$/.test(f.sha256!)));
});
test('the manifest hash is deterministic and changes with any read file', async () => {
  const a = (await discoverProject(memoryProject(webProject).reader)).manifest, b = (await discoverProject(memoryProject(webProject).reader)).manifest;
  assert.equal(a.hash, b.hash);
  const changed = (await discoverProject(memoryProject({ ...webProject, 'src/theme.css': webProject['src/theme.css'] + ' ' }).reader)).manifest;
  assert.notEqual(changed.hash, a.hash);
});
test('refused, oversized, symlinked and over-budget files are reported, never fatal and never followed', async () => {
  const files: Files = { ...webProject, 'src/components/Evil.tsx': { symlink: true }, 'src/components/Big.tsx': 'x'.repeat(5000), 'src/secret.pem': 'k' };
  const { reader, log } = memoryProject(files, { maxFileBytes: 4000 });
  const { manifest } = await discoverProject(reader);
  assert.ok(!log.includes('read src/components/Evil.tsx'), 'symlinks are listed, never read');
  const codes = manifest.diagnostics.map(d => `${d.code}:${d.path}`);
  assert.ok(codes.includes('symlink_skipped:src/components/Evil.tsx'), codes.join());
  assert.ok(codes.includes('project_too_large:src/components/Big.tsx'), codes.join());
  assert.equal(manifest.components.length, 4, 'the safe components are still discovered');
  const limited = await discoverProject(memoryProject(webProject).reader, { limits: { maxReads: 3 } });
  assert.equal(limited.stats.read, 3); assert.equal(limited.manifest.truncated, true);
  assert.ok(limited.manifest.diagnostics.some(d => d.code === 'limit'));
});
test('refusals from native (denied path, not found) become diagnostics', async () => {
  const { reader } = memoryProject(webProject);
  const wrapped = { ...reader, read: async (path: string) => { if (path === 'src/theme.css') throw Object.assign(new Error('nope'), { code: 'project_denied' }); return reader.read(path); } };
  const { manifest } = await discoverProject(wrapped);
  assert.ok(manifest.diagnostics.some(d => d.code === 'project_denied' && d.path === 'src/theme.css'));
  assert.ok(!manifest.tokens.some(t => t.path === 'src/theme.css'));
});
test('warm discovery re-reads only changed files and reuses the rest', async () => {
  const modified: Record<string, number> = {};
  const cold = await discoverProject(memoryProject(webProject, { modified }).reader);
  assert.equal(cold.stats.read, 10); assert.equal(cold.stats.reused, 0);
  const warm = await discoverProject(memoryProject(webProject, { modified }).reader, { previous: cold.manifest });
  assert.equal(warm.stats.read, 0); assert.equal(warm.stats.reused, 10); assert.equal(warm.manifest.hash, cold.manifest.hash);
  const edited = { ...webProject, 'src/components/Button.tsx': (webProject['src/components/Button.tsx'] as string).replace('label: string', 'text: string') };
  const next = await discoverProject(memoryProject(edited, { modified: { 'src/components/Button.tsx': 2 } }).reader, { previous: cold.manifest });
  assert.equal(next.stats.read, 1); assert.equal(next.stats.reused, 9);
  assert.equal(next.manifest.components.find(c => c.name === 'Button')!.props[0].name, 'text');
  const removed = { ...webProject }; delete removed['src/components/Chip.svelte'];
  const gone = await discoverProject(memoryProject(removed, { modified }).reader, { previous: cold.manifest });
  assert.ok(!gone.manifest.components.some(c => c.name === 'Chip')); assert.ok(!gone.manifest.files.some(f => f.path.endsWith('Chip.svelte')));
});
test('the compact manifest is small, and component interfaces are queried on demand', async () => {
  const { manifest } = await discoverProject(memoryProject(webProject).reader);
  const compact = compactManifest(manifest);
  assert.ok(compact.includes('Button') && compact.includes('MetricCard') && compact.includes('color-primary'));
  assert.ok(!compact.includes('onClick'), 'full prop lists are not in the compact view');
  assert.ok(compact.length < JSON.stringify(manifest).length * 0.4, `${compact.length} vs ${JSON.stringify(manifest).length}`);
  assert.deepEqual(queryComponent(manifest, 'Button').props.map(p => p.name), ['label', 'variant', 'onClick']);
  assert.throws(() => queryComponent(manifest, 'Nope'), { code: 'unknown_component' });
  assert.deepEqual(queryTokens(manifest, { prefix: 'color.' }).map(t => t.name), ['color.accent', 'color.text']);
  assert.equal(queryTokens(manifest, { limit: 2 }).length, 2);
  assert.ok(compactManifest(manifest, { maxTokens: 2 }).includes('+'), 'truncation says how many more can be queried');
});
test('native projects: SwiftUI views and AppKit classes map recipes onto the HTML kit catalog', async () => {
  const { manifest } = await discoverProject(memoryProject(swiftProject).reader);
  assert.equal(manifest.platform, 'native'); assert.deepEqual(manifest.frameworks, ['appkit', 'swiftui']);
  assert.deepEqual(manifest.components.map(c => c.name).sort(), ['LegacyView', 'Mystery', 'SettingsPane', 'SettingsRow']);
  assert.ok(!manifest.components.some(c => c.name === 'Hidden'), 'dependency folders are skipped');
  const row = manifest.components.find(c => c.name === 'SettingsRow')!;
  assert.deepEqual(row.props.map(p => `${p.name}${p.optional ? '?' : ''}:${p.type}`), ['title:String', 'isOn:Binding<Bool>']);
  assert.equal(row.recipe!.type, 'HStack');
  assert.deepEqual(row.recipe!.kids!.map(k => k.type), ['Text', 'Spacer', 'Toggle']);
  assert.equal(row.recipe!.kids![0].props!.text, 'Notifications'); assert.equal(row.recipe!.kids![2].props!.title, 'Enabled');
  const legacy = manifest.components.find(c => c.name === 'LegacyView')!;
  assert.deepEqual(legacy.recipe!.kids!.map(k => k.type), ['Button', 'TextField']);
  const mapped = (node: { type: string; kids?: unknown[] }): string[] => [node.type, ...((node.kids ?? []) as { type: string; kids?: unknown[] }[]).flatMap(mapped)];
  for (const component of manifest.components) for (const type of mapped(component.recipe!)) assert.ok(type === 'ref' || Object.hasOwn(catalog, canonicalType(type)), `${component.name} maps ${type}`);
});
test('a native recipe expands into kit nodes that render, with unknown custom views left as visible placeholders', async () => {
  const { manifest } = await discoverProject(memoryProject(swiftProject).reader);
  const template = recipeTemplate(manifest, 'SettingsPane', { prefix: 'pane', depth: 3 });
  assert.equal(template.type, 'VStack');
  const types = (n: { type: string; kids?: unknown[] }): string[] => [n.type, ...((n.kids ?? []) as { type: string; kids?: unknown[] }[]).flatMap(types)];
  assert.deepEqual(types(template).slice(0, 6), ['VStack', 'Text', 'HStack', 'Text', 'Spacer', 'Toggle']);
  assert.ok(types(template).includes('GroupBox'), 'unresolved custom view is a labeled placeholder');
  const state = createDocument('doc');
  const next = reduce(state, expandRecord({ id: 'r', ops: [{ op: 'add', to: 'root', ...template }] }, { actorId: 'p', scopeId: 'root', branchId: 'main', baseRevision: state.revision }));
  assert.doesNotThrow(() => createRenderPlan(next));
  assert.equal(new Set(Object.keys(next.nodes)).size, Object.keys(next.nodes).length);
  assert.throws(() => recipeTemplate(manifest, 'Nope', { prefix: 'x' }), { code: 'unknown_component' });
});
test('project tokens map to kit props only as a labeled approximation', async () => {
  const { manifest } = await discoverProject(memoryProject(webProject).reader);
  // An `accent` token outranks `primary`; ties break by name. The mapping is advisory.
  assert.deepEqual(kitTokenProps(manifest), { accent: '#ff375f', source: 'color.accent' });
  const none = (await discoverProject(memoryProject({ 'a.css': ':root{--x:1px}' }).reader)).manifest;
  assert.deepEqual(kitTokenProps(none), {});
});
