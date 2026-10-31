import { z } from 'zod';
import { hashJson } from '../engine/hash.ts';
import { CanvasError } from '../engine/model.ts';
import { interactionSnapshotSchema, resourceSchema } from '../engine/protocol.ts';
import type { DocumentState, InteractionSnapshot, Resource } from '../engine/protocol.ts';
import type { Manifest } from './manifest.ts';
// Preview adapters. The built-in kit is the default and needs no project tooling. A project
// adapter is chosen explicitly, declares exactly what it can and cannot do, and any adapter
// that runs project code lives in a separate unprivileged web view that talks to the shell
// only through the validated, data-only channel below. The shell document never runs it.
export type AdapterId = 'builtin-kit' | 'project-tokens' | 'native-recipes' | 'isolated-web';
export type Capabilities = Readonly<{
  id: AdapterId; label: string;
  fidelity: 'kit' | 'token-approximation' | 'recipe-approximation' | 'real-components' | 'fixture';
  approximation: boolean; approximationLabel: string | null;
  runsProjectCode: boolean; isolation: 'none' | 'separate-webview';
  interactive: boolean; perControlHistory: boolean; stateCapture: boolean;
  reload: 'keyed-patch' | 'document-reload'; platforms: readonly string[];
}>;
const declare = (caps: Capabilities): Capabilities => Object.freeze({ ...caps, platforms: Object.freeze([...caps.platforms]) as readonly string[] });
const declarations: Record<AdapterId, Capabilities> = {
  'builtin-kit': declare({ id: 'builtin-kit', label: 'Built-in Apple-style kit', fidelity: 'kit', approximation: false, approximationLabel: null, runsProjectCode: false, isolation: 'none', interactive: true, perControlHistory: true, stateCapture: true, reload: 'keyed-patch', platforms: ['any'] }),
  'project-tokens': declare({ id: 'project-tokens', label: 'Built-in kit with project tokens', fidelity: 'token-approximation', approximation: true,
    approximationLabel: 'Approximation: the built-in kit with the project accent color. It is not the project\'s own components.',
    runsProjectCode: false, isolation: 'none', interactive: true, perControlHistory: true, stateCapture: true, reload: 'keyed-patch', platforms: ['web', 'native'] }),
  'native-recipes': declare({ id: 'native-recipes', label: 'SwiftUI/AppKit recipes on the HTML kit', fidelity: 'recipe-approximation', approximation: true,
    approximationLabel: 'Approximation: SwiftUI/AppKit views mapped to the HTML kit by recipe. This is not native execution.',
    runsProjectCode: false, isolation: 'none', interactive: true, perControlHistory: true, stateCapture: true, reload: 'keyed-patch', platforms: ['native'] }),
  'isolated-web': declare({ id: 'isolated-web', label: 'Isolated project web adapter', fidelity: 'real-components', approximation: false, approximationLabel: null,
    runsProjectCode: true, isolation: 'separate-webview', interactive: true, perControlHistory: false, stateCapture: false, reload: 'document-reload', platforms: ['web'] }),
};
export const capabilitiesFor = (id: AdapterId): Capabilities => declarations[id];
const hash = z.string().regex(/^[0-9a-f]{64}$/);
const requestSchema = z.strictObject({ adapter: z.enum(['builtin-kit', 'project-tokens', 'native-recipes', 'isolated-web']), manifestHash: hash.optional(), confirm: z.literal(true).optional() });
export type AdapterSelection = { adapter: AdapterId; manifestHash: string | null };
/**
 * The explicit choice of an adapter. Nothing runs by default: a project adapter needs the
 * manifest it was chosen against, and one that executes project code also needs `confirm`
 * and an installed isolated implementation.
 */
export function selectAdapter(request: unknown, manifest: Manifest | null, installed: ReadonlySet<AdapterId>): { selection: AdapterSelection; capabilities: Capabilities; label: string | null } {
  const parsed = requestSchema.safeParse(request);
  if (!parsed.success) throw new CanvasError('adapter_request', 'expected { adapter, manifestHash?, confirm? } with a known adapter');
  const { adapter, manifestHash, confirm } = parsed.data, capabilities = declarations[adapter];
  const accept = () => ({ selection: { adapter, manifestHash: manifest ? manifest.hash : null }, capabilities, label: capabilities.approximationLabel });
  if (adapter === 'builtin-kit') return { selection: { adapter, manifestHash: null }, capabilities, label: null };
  if (!manifest) throw new CanvasError('manifest_required', 'discover the project first');
  if (manifestHash !== manifest.hash) throw new CanvasError('manifest_changed', 'name the manifest hash this adapter is chosen against; discover again if the project changed');
  const native = manifest.platform === 'native' || manifest.platform === 'mixed', web = manifest.platform === 'web' || manifest.platform === 'mixed';
  if (adapter === 'project-tokens' && !manifest.tokens.some(t => t.kind === 'color')) throw new CanvasError('adapter_unavailable', 'the project has no color tokens');
  if (adapter === 'native-recipes' && !(native && manifest.components.some(c => c.recipe))) throw new CanvasError('adapter_unavailable', 'the project has no SwiftUI or AppKit recipes');
  if (adapter === 'isolated-web') {
    if (!web) throw new CanvasError('adapter_unavailable', 'the project is not a web project');
    if (confirm !== true) throw new CanvasError('confirmation_required', 'running project code needs an explicit confirmation');
    if (!installed.has('isolated-web')) throw new CanvasError('adapter_unavailable', 'no isolated project adapter is installed in this build');
  }
  return accept();
}
/** The provider resource that records which adapter, against which manifest, a canvas was built with. */
export function adapterResource(selection: AdapterSelection, manifest: Manifest, dependencies: Resource['dependencies'] = []): Resource {
  const body = { resourceId: 'project.adapter', version: `${selection.adapter}@${manifest.hash.slice(0, 16)}`, kind: 'provider' as const, dependencies };
  return resourceSchema.parse({ ...body, hash: hashJson(body) });
}
// The adapter surface named by the design: mount, apply, captureState, restoreState,
// resolveElement and dispose.
export type ApplyResult = { deferred: boolean; resets: { nodeId: string; reason: string }[]; revision: string };
export interface PreviewAdapter {
  readonly capabilities: Capabilities;
  mount(target: { nonce: string }): Promise<void>;
  apply(state: DocumentState, presentation?: unknown): Promise<ApplyResult>;
  captureState(revision: string, scopeId: string): Promise<InteractionSnapshot>;
  restoreState(snapshot: InteractionSnapshot, scopeId: string): Promise<void>;
  resolveElement(nodeId: string): Promise<{ nodeId: string; bounds: { x: number; y: number; width: number; height: number } | null } | null>;
  dispose(): Promise<void>;
}
/** An adapter that runs project code is refused here. It belongs in the unprivileged view. */
export function mountInShell<T extends Pick<PreviewAdapter, 'capabilities'>>(adapter: T): T {
  if (adapter.capabilities.runsProjectCode) throw new CanvasError('isolation_required', 'project code runs only in a separate unprivileged web view, never in the shell document');
  return adapter;
}
// The channel between the shell and an isolated adapter. Both directions carry plain data
// only. Project code can say what it rendered or selected; it cannot name a native effect.
const CHANNEL = 'canvas-project-1';
const id = z.string().min(1).max(256);
const fromAdapter = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('ready') }),
  z.strictObject({ kind: z.literal('applied'), revision: id }),
  z.strictObject({ kind: z.literal('selection'), nodeId: id, revision: id }),
  z.strictObject({ kind: z.literal('state'), snapshot: interactionSnapshotSchema }),
  z.strictObject({ kind: z.literal('error'), message: z.string().max(500) }),
]);
export type AdapterMessage = z.infer<typeof fromAdapter>;
const toAdapter = z.discriminatedUnion('kind', [
  z.strictObject({ kind: z.literal('mount') }),
  z.strictObject({ kind: z.literal('apply'), state: z.unknown(), presentation: z.unknown().optional() }),
  z.strictObject({ kind: z.literal('capture'), revision: id, scopeId: id }),
  z.strictObject({ kind: z.literal('restore'), snapshot: z.unknown(), scopeId: id }),
  z.strictObject({ kind: z.literal('resolve'), nodeId: id }),
  z.strictObject({ kind: z.literal('dispose') }),
]);
export type HostMessage = z.infer<typeof toAdapter>;
function plainData(value: unknown, depth = 0, budget = { nodes: 0 }): boolean {
  if (++budget.nodes > 200_000 || depth > 64) return false;
  if (value === null || typeof value === 'boolean' || typeof value === 'string') return true;
  if (typeof value === 'number') return Number.isFinite(value);
  if (Array.isArray(value)) return value.every(v => plainData(v, depth + 1, budget));
  if (typeof value !== 'object') return false;
  const proto = Object.getPrototypeOf(value);
  return (proto === Object.prototype || proto === null) && Object.values(value as object).every(v => plainData(v, depth + 1, budget));
}
export type AcceptResult = { ok: true; message: AdapterMessage } | { ok: false; reason: 'source' | 'origin' | 'nonce' | 'schema' | 'size' };
export class AdapterChannel {
  private opts: { source: unknown; origin: string; nonce: string; maxBytes: number; post: (message: unknown) => void };
  constructor(opts: { source: unknown; origin: string; nonce: string; maxBytes?: number; post: (message: unknown) => void }) { this.opts = { maxBytes: 1024 * 1024, ...opts }; }
  accept(event: { source: unknown; origin: string; data: unknown }): AcceptResult {
    if (event.source !== this.opts.source) return { ok: false, reason: 'source' };
    if (event.origin !== this.opts.origin) return { ok: false, reason: 'origin' };
    let size: number;
    try { size = JSON.stringify(event.data)?.length ?? 0; } catch { return { ok: false, reason: 'schema' }; }
    if (size > this.opts.maxBytes) return { ok: false, reason: 'size' };
    const data = event.data as Record<string, unknown> | null;
    if (data === null || typeof data !== 'object' || Array.isArray(data) || data.channel !== CHANNEL) return { ok: false, reason: 'schema' };
    if (data.nonce !== this.opts.nonce) return { ok: false, reason: 'nonce' };
    const { channel: _c, nonce: _n, ...rest } = data;
    const parsed = fromAdapter.safeParse(rest);
    return parsed.success ? { ok: true, message: parsed.data } : { ok: false, reason: 'schema' };
  }
  send(message: HostMessage): void {
    const parsed = toAdapter.safeParse(message);
    if (!parsed.success || !plainData(message)) throw new CanvasError('adapter_message', 'host messages are known kinds carrying plain data only');
    const data = { channel: CHANNEL, nonce: this.opts.nonce, ...JSON.parse(JSON.stringify(message)) };
    if (JSON.stringify(data).length > this.opts.maxBytes) throw new CanvasError('adapter_message', 'host message exceeds the channel bound');
    this.opts.post(data);
  }
}
/**
 * A protocol fixture standing in for the unprivileged project view. It answers through the
 * same validated channel a real adapter would use, which is what the tests exercise. It
 * renders nothing and runs no project code: it is not a real project renderer.
 */
export class FixtureWebAdapter implements PreviewAdapter {
  readonly capabilities: Capabilities = declare({ ...declarations['isolated-web'], fidelity: 'fixture', label: 'Fixture web adapter', approximation: true, approximationLabel: 'Fixture adapter: a protocol fixture, not a real project renderer.' });
  private port: { post(message: unknown): void };
  private channel?: AdapterChannel;
  private state?: DocumentState;
  private disposed = false;
  private frame = {};
  constructor(port: { post(message: unknown): void }) { this.port = port; }
  private live() { if (this.disposed) throw new CanvasError('adapter_disposed', 'adapter is disposed'); if (!this.channel) throw new CanvasError('adapter_unmounted', 'mount the adapter first'); return this.channel; }
  // The fixture frame's side of the conversation.
  private reply(message: unknown): AdapterMessage {
    const result = this.channel!.accept({ source: this.frame, origin: 'fixture', data: { channel: CHANNEL, nonce: this.nonce, ...(message as object) } });
    if (!result.ok) throw new CanvasError('adapter_message', `adapter reply refused: ${result.reason}`);
    return result.message;
  }
  private nonce = '';
  async mount(target: { nonce: string }) {
    this.nonce = target.nonce;
    this.channel = new AdapterChannel({ source: this.frame, origin: 'fixture', nonce: target.nonce, post: m => this.port.post(m) });
    this.channel.send({ kind: 'mount' }); this.reply({ kind: 'ready' });
  }
  async apply(state: DocumentState, presentation?: unknown): Promise<ApplyResult> {
    this.live().send({ kind: 'apply', state, ...(presentation !== undefined ? { presentation } : {}) });
    this.reply({ kind: 'applied', revision: state.revision });
    this.state = structuredClone(state);
    return { deferred: false, resets: [], revision: state.revision };
  }
  async captureState(revision: string, scopeId: string): Promise<InteractionSnapshot> {
    const channel = this.live();
    if (!this.state || this.state.revision !== revision) throw new CanvasError('revision', 'capture revision is not fully rendered');
    channel.send({ kind: 'capture', revision, scopeId });
    const snapshot = { schemaVersion: 1, revision, controls: [] };
    const message = this.reply({ kind: 'state', snapshot });
    return interactionSnapshotSchema.parse(message.kind === 'state' ? message.snapshot : snapshot);
  }
  async restoreState(snapshot: InteractionSnapshot, scopeId: string) { this.live().send({ kind: 'restore', snapshot, scopeId }); }
  async resolveElement(nodeId: string) {
    this.live().send({ kind: 'resolve', nodeId });
    return this.state && Object.hasOwn(this.state.nodes, nodeId) ? { nodeId, bounds: null } : null;
  }
  async dispose() { if (this.channel && !this.disposed) this.channel.send({ kind: 'dispose' }); this.disposed = true; this.state = undefined; }
}
