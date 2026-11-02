import { CanvasError, descendants } from '../engine/model.ts';
import { captureIdentity, supportsCapture } from '../engine/checkpoints.ts';
import { interactionSnapshotSchema } from '../engine/protocol.ts';
import type { DocumentState, InteractionSnapshot } from '../engine/protocol.ts';
import { AdapterChannel, capabilitiesFor } from './adapter.ts';
import type { AdapterMessage, ApplyResult, Bounds, Capabilities, HostMessage, PreviewAdapter } from './adapter.ts';
import type { AdapterManifest } from './adapter-manifest.ts';
import type { BundleFile } from './bundle.ts';
// The shell's side of the isolated project adapter. The project's own components run in a separate,
// unprivileged web view that native code owns. This class holds no project code and no authority: it
// builds schema-checked requests, hands them to native code, and validates every reply against the
// instance and nonce native code issued before it believes it.
export type PinnedBundle = { hash: string; files: BundleFile[] };
export interface NativeAdapterApi {
  /** Whether this build offers an adapter host for this canvas. */
  available(): Promise<boolean>;
  /** The live instance, after waiting for a recovery in progress. */
  current(): Promise<{ instanceId: string; nonce: string }>;
  /** Mounts exactly this pinned build; native code serves only these files, and only while their bytes still match. */
  mount(buildDir: string, bundle: PinnedBundle): Promise<{ instanceId: string; nonce: string }>;
  call(envelope: string): Promise<string>;
  dispose(): Promise<void>;
  region(rect: Bounds): Promise<void>;
}
type Reply<K extends AdapterMessage['kind']> = Extract<AdapterMessage, { kind: K }>;
type Reset = { nodeId: string; reason: string };
export type RecoveryState = 'recovering' | 'recovered' | 'failed';
const ORIGIN = 'fdproject://app';
/** How long dispose waits for the project to tidy up before native teardown, which never depends on the project. */
export const CLEANUP_MS = 1500;
export class IsolatedWebAdapter implements PreviewAdapter {
  readonly capabilities: Capabilities;
  readonly name: string;
  /** How many times the adapter was mounted again after its web process was replaced. */
  recoveries = 0;
  onRecovery?: (state: RecoveryState, detail?: string) => void;
  private api: NativeAdapterApi;
  private buildDir: string;
  private bundle: PinnedBundle;
  private committed: () => DocumentState;
  private instance = '';
  /** The instance that has been brought to the committed screen. A bound instance that is not ready is retried. */
  private ready = '';
  private source: object = {};
  private channel?: AdapterChannel;
  private outgoing = '';
  private applied: string | null = null;
  private appliedState: DocumentState | null = null;
  private disposed = false;
  private tail: Promise<unknown> = Promise.resolve();
  constructor(api: NativeAdapterApi, manifest: AdapterManifest, buildDir: string, bundle: PinnedBundle, committed: () => DocumentState) {
    this.api = api; this.buildDir = buildDir; this.bundle = bundle; this.committed = committed; this.name = manifest.name;
    const base = capabilitiesFor('isolated-web');
    this.capabilities = Object.freeze({ ...base, stateCapture: manifest.capabilities.stateCapture, perControlHistory: manifest.capabilities.perControlHistory, platforms: base.platforms });
  }
  get appliedRevision() { return this.applied; }
  /** Native code holds a mounted instance for this adapter (a refused or failed mount leaves nothing to tear down). */
  get mounted() { return this.instance !== ''; }
  private bind(live: { instanceId: string; nonce: string }) {
    this.instance = live.instanceId; this.source = {};
    this.channel = new AdapterChannel({ source: this.source, origin: ORIGIN, nonce: live.nonce, instance: live.instanceId, post: data => { this.outgoing = JSON.stringify(data); } });
  }
  /** Operations on one adapter never interleave: a recovery cannot rebind the channel under a call in flight. */
  private serial<T>(work: () => Promise<T>): Promise<T> {
    const next = this.tail.then(work, work);
    this.tail = next.catch(() => {});
    return next;
  }
  async mount() {
    this.bind(await this.api.mount(this.buildDir, this.bundle));
    await this.exchange({ kind: 'mount', payload: {} }, 'ready');
    this.ready = this.instance;
  }
  /** One request and its validated reply. A reply from any other instance, source, nonce or request is refused. */
  private async exchange<K extends AdapterMessage['kind']>(message: HostMessage, expected: K): Promise<Reply<K>> {
    if (this.disposed) throw new CanvasError('adapter_disposed', 'adapter is disposed');
    const channel = this.channel!, requestId = channel.send(message);
    const text = await this.api.call(this.outgoing);
    let data: unknown;
    try { data = JSON.parse(text); } catch { throw new CanvasError('adapter_reply', 'the adapter did not return JSON'); }
    const accepted = channel.accept({ source: this.source, origin: ORIGIN, data });
    if (!accepted.ok) throw new CanvasError('adapter_reply', `adapter reply refused: ${accepted.reason}`);
    if (accepted.id !== requestId) throw new CanvasError('adapter_reply', 'adapter reply answers another request');
    if (accepted.message.kind === 'error') throw new CanvasError('adapter_error', accepted.message.message);
    if (accepted.message.kind !== expected) throw new CanvasError('adapter_reply', `expected ${expected}, the adapter replied ${accepted.message.kind}`);
    return accepted.message as Reply<K>;
  }
  /**
   * After a web-process loss native code mounts a NEW instance of the same pinned build. The old instance's
   * replies are dead (the channel is rebound), and the committed revision is applied again before anything
   * else runs. The shell engine and the journal are never involved. Native code keeps the region and picking.
   */
  private async live(): Promise<void> {
    let current: { instanceId: string; nonce: string };
    try { current = await this.api.current(); }
    catch (error) { this.onRecovery?.('failed', String((error as Error).message ?? error)); throw error; }
    if (current.instanceId === this.ready) return;
    this.onRecovery?.('recovering');
    try {
      this.bind(current); this.recoveries++;
      await this.exchange({ kind: 'mount', payload: {} }, 'ready');
      const state = this.committed();
      const reply = await this.exchange({ kind: 'apply', payload: { state } }, 'applied');
      // The same acknowledgment check as an ordinary apply: nothing is published for a revision the page did not render.
      if (reply.revision !== state.revision) throw new CanvasError('adapter_reply', 'the adapter rendered another revision');
      this.applied = state.revision; this.appliedState = structuredClone(state); this.ready = current.instanceId;
    } catch (error) { this.onRecovery?.('failed', String((error as Error).message ?? error)); throw error; }
    this.onRecovery?.('recovered');
  }
  /** Notices a replaced instance and brings it back to the committed screen without any new operation. */
  reconnect(): Promise<void> { return this.serial(() => this.live()); }
  private request<K extends AdapterMessage['kind']>(message: HostMessage, expected: K): Promise<Reply<K>> {
    return this.serial(async () => {
      await this.live();
      try { return await this.exchange(message, expected); }
      catch (error) {
        // The instance can be replaced between the check and the call. Recover once and retry.
        if ((error as { code?: string }).code !== 'adapter_stale_instance') throw error;
        this.ready = ''; await this.live();
        return this.exchange(message, expected);
      }
    });
  }
  async apply(state: DocumentState, presentation?: unknown): Promise<ApplyResult> {
    const reply = await this.request({ kind: 'apply', payload: { state, ...(presentation !== undefined && presentation !== null ? { presentation } : {}) } }, 'applied');
    if (reply.revision !== state.revision) throw new CanvasError('adapter_reply', 'the adapter rendered another revision');
    this.applied = state.revision; this.appliedState = structuredClone(state);
    const resets: Reset[] = [...(reply.resets ?? [])];
    const wanted = presentation as { statePolicy?: string; scopeId?: string; interaction?: unknown } | null | undefined;
    if (wanted?.statePolicy === 'restore-captured' && wanted.interaction) {
      const interaction = interactionSnapshotSchema.safeParse(wanted.interaction);
      if (interaction.success && typeof wanted.scopeId === 'string') resets.push(...await this.restoreCaptured(state, interaction.data, wanted.scopeId));
    }
    return { deferred: false, resets, revision: state.revision };
  }
  /** The captured values this render asked for, restored for real. Anything not restored is reported, never assumed. */
  private async restoreCaptured(state: DocumentState, interaction: InteractionSnapshot, scopeId: string): Promise<Reset[]> {
    if (!this.capabilities.stateCapture) return interaction.controls.map(c => ({ nodeId: c.nodeId, reason: 'adapter does not restore captured state' }));
    const resets: Reset[] = [], send: InteractionSnapshot['controls'] = [];
    const scope = Object.hasOwn(state.nodes, scopeId) ? descendants(state, scopeId) : new Set<string>();
    for (const control of interaction.controls) {
      const node = Object.hasOwn(state.nodes, control.nodeId) ? state.nodes[control.nodeId] : undefined;
      if (!node || !scope.has(control.nodeId)) resets.push({ nodeId: control.nodeId, reason: 'captured control is gone or outside the restored scope' });
      else if (!supportsCapture(node) || captureIdentity(node) !== control.identity) resets.push({ nodeId: control.nodeId, reason: 'captured value incompatible with the current control' });
      else send.push(control);
    }
    if (send.length) {
      const reply = await this.request({ kind: 'restore', payload: { snapshot: { ...interaction, controls: send }, scopeId } }, 'restored');
      const restored = new Set(reply.nodeIds);
      for (const control of send) if (!restored.has(control.nodeId)) resets.push({ nodeId: control.nodeId, reason: 'adapter did not restore the captured value' });
    }
    return resets;
  }
  async captureState(revision: string, scopeId: string): Promise<InteractionSnapshot> {
    if (!this.capabilities.stateCapture) throw new CanvasError('adapter_unsupported', 'this adapter does not capture interaction state');
    if (this.applied !== revision) throw new CanvasError('revision', 'capture revision is not fully rendered');
    const reply = await this.request({ kind: 'capture', payload: { revision, scopeId } }, 'state');
    if (reply.revision !== revision) throw new CanvasError('adapter_reply', 'the adapter captured another revision');
    // Which controls may be captured, and as what, is the engine's rule: the adapter only supplies values for nodes it renders.
    const state = this.appliedState!, scope = descendants(state, scopeId), seen = new Set<string>(), controls: InteractionSnapshot['controls'] = [];
    for (const control of reply.controls) {
      const node = state.nodes[control.nodeId];
      if (!Object.hasOwn(state.nodes, control.nodeId) || !scope.has(control.nodeId) || seen.has(control.nodeId) || !supportsCapture(node)) continue;
      seen.add(control.nodeId); controls.push({ nodeId: control.nodeId, identity: captureIdentity(node), serializerVersion: 1, value: control.value });
    }
    return { schemaVersion: 1, revision, controls };
  }
  async restoreState(snapshot: InteractionSnapshot, scopeId: string) {
    if (!this.capabilities.stateCapture) throw new CanvasError('adapter_unsupported', 'this adapter does not restore interaction state');
    const state = this.appliedState;
    if (!state) throw new CanvasError('revision', 'nothing is rendered yet');
    const resets = await this.restoreCaptured(state, snapshot, scopeId);
    if (resets.length) throw new CanvasError('adapter_restore', resets.map(r => `${r.nodeId}: ${r.reason}`).join('; '));
  }
  async resolveElement(nodeId: string) {
    const reply = await this.request({ kind: 'resolve', payload: { nodeId } }, 'resolved');
    return reply.nodeId === nodeId && reply.bounds ? { nodeId, bounds: reply.bounds } : null;
  }
  async highlight(nodeId: string | null) { await this.request({ kind: 'highlight', payload: { nodeId } }, 'highlighted'); }
  /** Element at a point in the adapter's viewport, by the project's `data-fd-node` attribute. */
  async pickAt(x: number, y: number) {
    const reply = await this.request({ kind: 'pick', payload: { x, y } }, 'picked');
    return reply.nodeId && reply.bounds ? { nodeId: reply.nodeId, bounds: reply.bounds } : null;
  }
  /** While on, the user's clicks in the adapter view are held for `takePick` instead of reaching the page. */
  async setPickMode(enabled: boolean) { await this.request({ kind: 'pickmode', payload: { enabled } }, 'pickmode'); }
  async takePick() {
    const reply = await this.request({ kind: 'takepick', payload: {} }, 'picked');
    return reply.nodeId && reply.bounds ? { nodeId: reply.nodeId, bounds: reply.bounds } : null;
  }
  /** Bounded: a page that never answers its cleanup cannot keep the view alive, and native teardown never waits for it. */
  async dispose() {
    if (this.disposed) return;
    const cleanup = this.exchange({ kind: 'dispose', payload: {} }, 'disposed').catch(() => {});
    await Promise.race([cleanup, new Promise<void>(resolve => setTimeout(resolve, CLEANUP_MS))]);
    this.disposed = true; this.applied = null; this.appliedState = null;
    await this.api.dispose();
  }
}
