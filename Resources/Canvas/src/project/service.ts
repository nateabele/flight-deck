import { z } from 'zod';
import { CanvasError } from '../engine/model.ts';
import type { CanvasEngine } from '../engine/commit.ts';
import type { CanvasHost, Json, Resource } from '../engine/protocol.ts';
import { adapterResource, selectAdapter } from './adapter.ts';
import type { AdapterId } from './adapter.ts';
import { discoverProject } from './discover.ts';
import type { ProjectReader } from './discover.ts';
import { analyzeHtml } from './html.ts';
import { compactManifest, kitTokenProps, queryComponent, queryTokens, recipeTemplate } from './manifest.ts';
import type { Manifest } from './manifest.ts';
import { manifestResource, projectResources, registerProjectResources } from './register.ts';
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
  z.strictObject({ kind: z.literal('project.adapter'), adapter: z.string(), manifestHash: z.string().optional(), confirm: z.boolean().optional() }),
  z.strictObject({ kind: z.literal('html.analyze'), html: z.string() }),
]);
export type ProjectQuery = z.input<typeof querySchema>;
export const isProjectKind = (kind: unknown): boolean => typeof kind === 'string' && (kind.startsWith('project.') || kind.startsWith('html.'));
export class ProjectService {
  private opts: { reader: ProjectReader; engine: Pick<CanvasEngine, 'submitMetadata'>; host: Pick<CanvasHost, 'putBlob'>; canvasId: string; actorId: string; scopeId: () => string; installed: ReadonlySet<AdapterId> };
  private manifest: Manifest | null = null;
  private label: string | null = null;
  constructor(opts: { reader: ProjectReader; engine: Pick<CanvasEngine, 'submitMetadata'>; host: Pick<CanvasHost, 'putBlob'>; canvasId: string; actorId: string; scopeId: () => string; installed?: ReadonlySet<AdapterId> }) {
    this.opts = { installed: new Set(), ...opts };
  }
  /** Shown beside the preview while an approximating adapter is selected. */
  get approximationLabel() { return this.label; }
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
        const { kind: _, ...request } = q;
        const chosen = selectAdapter(request, this.manifest, this.opts.installed);
        if (chosen.selection.adapter === 'builtin-kit') { this.label = null; return { label: null, capabilities: chosen.capabilities, refs: [] } as unknown as Json; }
        const manifest = this.need(), pinned = manifestResource(manifest);
        const adapter = adapterResource(chosen.selection, manifest, [ref(pinned.resource)]);
        // The choice is recorded as resources, so a checkpoint can pin the adapter and the exact
        // manifest bytes it was chosen against.
        await this.opts.host.putBlob(this.opts.canvasId, pinned.blob.bytes);
        const meta = { actorId: this.opts.actorId, scopeId: this.opts.scopeId() };
        for (const resource of [pinned.resource, adapter]) {
          const id = `project-adapter:${resource.resourceId}@${resource.version}`;
          await this.opts.engine.submitMetadata({ eventId: id, transactionId: id, kind: 'resource', payload: resource, ...meta });
        }
        this.label = chosen.label;
        return { label: chosen.label, capabilities: chosen.capabilities, refs: [adapter, pinned.resource].sort((a, b) => a.resourceId < b.resourceId ? -1 : 1).map(ref) } as unknown as Json;
      }
      case 'html.analyze': return { ...analyzeHtml(q.html), scriptsRun: false, reload: 'on-change' } as unknown as Json;
    }
  }
}
const ref = (r: Resource) => ({ resourceId: r.resourceId, version: r.version, hash: r.hash });
