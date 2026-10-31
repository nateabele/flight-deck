import { z } from 'zod';
import { CanvasError } from '../engine/model.ts';
import type { CanvasEngine } from '../engine/commit.ts';
import type { CanvasHost, Json, Resource } from '../engine/protocol.ts';
import { adapterResource, selectAdapter } from './adapter.ts';
import { parseAdapterManifest } from './adapter-manifest.ts';
import type { AdapterManifest } from './adapter-manifest.ts';
import { hashBundle } from './bundle.ts';
import type { PinnedBundle } from './isolated.ts';
import type { AdapterId } from './adapter.ts';
import { discoverProject } from './discover.ts';
import type { ProjectReader } from './discover.ts';
import { analyzeHtml } from './html.ts';
import { compactManifest, kitTokenProps, queryComponent, queryTokens, recipeTemplate } from './manifest.ts';
import type { Manifest } from './manifest.ts';
import { bundleResource, manifestResource, projectResources, registerProjectResources } from './register.ts';
// The project-aware surface the agent queries. Discovery is read-only; interfaces are fetched
// one at a time; registering a file makes it an immutable resource. Every answer is TypeScript's
// interpretation. Swift only bounded the file access underneath the reader.
const names = z.array(z.string().min(1).max(1024)).max(32);
const querySchema = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('project.discover'), refresh: z.boolean().optional() }),
  z.strictObject({ kind: z.literal('project.component'), name: z.string().min(1).max(128) }),
  z.strictObject({ kind: z.literal('project.tokens'), prefix: z.string().max(128).optional(), tokenKind: z.enum(['color', 'dimension', 'font', 'shadow', 'other']).optional(), limit: z.number().int().min(1).max(500).optional() }),
  z.strictObject({ kind: z.literal('project.recipe'), name: z.string().min(1).max(128), prefix: z.string().regex(/^[\w.-]{1,48}$/).default('n'), depth: z.number().int().min(0).max(6).optional() }),
  z.strictObject({ kind: z.literal('project.register'), tokens: names.optional(), components: names.optional(), assets: names.optional() }),
  z.strictObject({ kind: z.literal('project.adapter'), adapter: z.string(), manifestHash: z.string().optional(), confirm: z.boolean().optional(), buildDir: z.string().min(1).max(1024).optional() }),
  z.strictObject({ kind: z.literal('html.analyze'), html: z.string() }),
]);
export type ProjectQuery = z.input<typeof querySchema>;
export const isProjectKind = (kind: unknown): boolean => typeof kind === 'string' && (kind.startsWith('project.') || kind.startsWith('html.'));
const SELECTION_CODE = 'project.adapter.selected';
const NOT_RUNNING = 'Project adapter selected earlier is not running. Select it again to run project code.';
/** What the shell offers for running the project's own code: native mounts the separate view, the shell drives it. */
export interface IsolatedHost {
  readonly available: boolean;
  activate(buildDir: string, manifest: AdapterManifest, bundle: PinnedBundle): Promise<void>;
  deactivate(): Promise<void>;
}
type Options = { reader: ProjectReader; engine: Pick<CanvasEngine, 'submitMetadata' | 'diagnostics'>; host: Pick<CanvasHost, 'putBlob'>; canvasId: string; actorId: string; scopeId: () => string; installed?: ReadonlySet<AdapterId>; isolated?: IsolatedHost };
const safeRelativeDir = (value: string) => !value.startsWith('/') && !value.includes('\\') && value.split('/').every(part => part !== '' && part !== '.' && part !== '..');
export class ProjectService {
  private opts: Options & { installed: ReadonlySet<AdapterId> };
  private manifest: Manifest | null = null;
  private label: string | null = null;
  private selected: AdapterId = 'builtin-kit';
  private running: string | null = null;
  constructor(opts: Options) {
    this.opts = { installed: new Set(), ...opts };
    // The selection is journaled, so a recovered canvas shows what it showed before. The latest record wins.
    // An isolated adapter is never started by recovery: project code runs only after a fresh, explicit selection.
    for (const record of opts.engine.diagnostics) {
      if (record.code !== SELECTION_CODE) continue;
      try { const value = JSON.parse(record.explanation) as { adapter: AdapterId; label: string | null }; this.selected = value.adapter; this.label = value.adapter === 'isolated-web' ? NOT_RUNNING : value.label; } catch { /* a foreign record is not a selection */ }
    }
  }
  get selectedAdapter() { return this.selected; }
  private async recordSelection(adapter: AdapterId, label: string | null, details: Record<string, string | null>) {
    const record = JSON.stringify({ adapter, label, ...details });
    const last = this.opts.engine.diagnostics.filter(d => d.code === SELECTION_CODE).at(-1);
    // The built-in kit is the default; choosing it when nothing else was ever chosen records nothing.
    if (last?.explanation === record || (!last && adapter === 'builtin-kit')) { this.selected = adapter; this.label = label; return; }
    const id = `project-selection:${this.opts.engine.diagnostics.filter(d => d.code === SELECTION_CODE).length + 1}`;
    await this.opts.engine.submitMetadata({ eventId: id, transactionId: id, kind: 'diagnostic', actorId: this.opts.actorId, scopeId: this.opts.scopeId(), payload: { code: SELECTION_CODE, explanation: record } });
    this.selected = adapter; this.label = label;
  }
  /** Shown beside the preview while an approximating adapter is selected. */
  get approximationLabel() { return this.selected === 'isolated-web' ? null : this.label; }
  /** What the status line says about the active adapter, including the isolated one and a recovered, stopped one. */
  get statusNote() { return this.selected === 'isolated-web' ? (this.running ? this.label : NOT_RUNNING) : this.label; }
  private async leave() {
    if (this.running === null) return;
    this.running = null; await this.opts.isolated?.deactivate();
  }
  private need(): Manifest {
    if (!this.manifest) throw new CanvasError('manifest_required', 'run project.discover first');
    return this.manifest;
  }
  async handle(input: unknown): Promise<Json> {
    const parsed = querySchema.safeParse(input);
    if (!parsed.success) throw new CanvasError('project_query', parsed.error.issues.slice(0, 2).map(i => `${i.path.join('.') || 'query'}: ${i.message}`).join('; '));
    const q = parsed.data;
    switch (q.kind) {
      case 'project.discover': {
        const { manifest, stats } = await discoverProject(this.opts.reader, q.refresh ? {} : { previous: this.manifest ?? undefined });
        this.manifest = manifest;
        return { compact: compactManifest(manifest), hash: manifest.hash, platform: manifest.platform, truncated: manifest.truncated, stats, diagnostics: manifest.diagnostics.slice(0, 10) } as unknown as Json;
      }
      case 'project.component': return queryComponent(this.need(), q.name) as unknown as Json;
      case 'project.tokens': {
        const manifest = this.need();
        return { tokens: queryTokens(manifest, { prefix: q.prefix, kind: q.tokenKind, limit: q.limit }), kitProps: kitTokenProps(manifest) } as unknown as Json;
      }
      case 'project.recipe': return { node: recipeTemplate(this.need(), q.name, { prefix: q.prefix, depth: q.depth }) } as unknown as Json;
      case 'project.register': {
        const bundle = await projectResources(this.need(), q, path => this.opts.reader.read(path));
        await registerProjectResources(this.opts.engine, this.opts.host, this.opts.canvasId, bundle, { eventPrefix: 'project', scopeId: this.opts.scopeId(), actorId: this.opts.actorId });
        return { refs: bundle.resources.map(ref) } as unknown as Json;
      }
      case 'project.adapter': {
        const { kind: _, buildDir, ...request } = q;
        const installed = new Set<AdapterId>([...this.opts.installed, ...(this.opts.isolated?.available ? ['isolated-web' as const] : [])]);
        const chosen = selectAdapter(request, this.manifest, installed);
        if (chosen.selection.adapter === 'builtin-kit') {
          await this.leave(); await this.recordSelection('builtin-kit', null, { manifestHash: null });
          return { label: null, capabilities: chosen.capabilities, refs: [] } as unknown as Json;
        }
        const manifest = this.need(), pinned = manifestResource(manifest);
        const extras: { resource: Resource; blob: { hash: string; bytes: Uint8Array } }[] = [pinned];
        let isolatedInfo: { adapterManifest: AdapterManifest; bundle: PinnedBundle; bundleHash: string; dir: string } | null = null;
        if (chosen.selection.adapter === 'isolated-web') {
          if (!buildDir) throw new CanvasError('build_dir_required', 'name the build output folder to run, for example {"buildDir":"dist"}; nothing is built or installed');
          if (!safeRelativeDir(buildDir)) throw new CanvasError('adapter_request', 'buildDir is a relative folder path without . or .. parts');
          const adapterManifest = parseAdapterManifest(await this.opts.reader.read(`${buildDir}/fd-adapter.json`));
          const bundle = await hashBundle(this.opts.reader, buildDir);
          extras.push(bundleResource(bundle));
          isolatedInfo = { adapterManifest, bundle: { hash: bundle.hash, files: bundle.files }, bundleHash: bundle.hash, dir: buildDir };
        }
        const adapter = adapterResource(chosen.selection, manifest, extras.map(e => ref(e.resource)), isolatedInfo?.bundleHash);
        // Mount first: a build that fails to load records nothing. The choice is then recorded as resources, so a
        // checkpoint can pin the adapter, the manifest it was chosen against and the exact build output it ran.
        await this.leave();
        if (isolatedInfo) { await this.opts.isolated!.activate(isolatedInfo.dir, isolatedInfo.adapterManifest, isolatedInfo.bundle); this.running = isolatedInfo.adapterManifest.name; }
        const meta = { actorId: this.opts.actorId, scopeId: this.opts.scopeId() };
        for (const { blob } of extras) await this.opts.host.putBlob(this.opts.canvasId, blob.bytes);
        for (const resource of [...extras.map(e => e.resource), adapter]) {
          const id = `project-adapter:${resource.resourceId}@${resource.version}`;
          await this.opts.engine.submitMetadata({ eventId: id, transactionId: id, kind: 'resource', payload: resource, ...meta });
        }
        const label = isolatedInfo ? `Project adapter "${isolatedInfo.adapterManifest.name}": the project's own components, in an isolated view.` : chosen.label;
        await this.recordSelection(chosen.selection.adapter, label, { manifestHash: manifest.hash, ...(isolatedInfo ? { buildDir: isolatedInfo.dir, bundleHash: isolatedInfo.bundleHash } : {}) });
        const capabilities = isolatedInfo ? { ...chosen.capabilities, stateCapture: isolatedInfo.adapterManifest.capabilities.stateCapture, perControlHistory: isolatedInfo.adapterManifest.capabilities.perControlHistory } : chosen.capabilities;
        return { label, capabilities, refs: [adapter, ...extras.map(e => e.resource)].sort((a, b) => a.resourceId < b.resourceId ? -1 : 1).map(ref) } as unknown as Json;
      }
      case 'html.analyze': return { ...analyzeHtml(q.html), scriptsRun: false, reload: 'on-change' } as unknown as Json;
    }
  }
}
const ref = (r: Resource) => ({ resourceId: r.resourceId, version: r.version, hash: r.hash });
