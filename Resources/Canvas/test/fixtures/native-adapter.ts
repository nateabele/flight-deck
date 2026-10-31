import type { NativeAdapterApi } from '../../src/project/isolated.ts';
import type { DocumentState } from '../../src/engine/protocol.ts';
// A stand-in for native code's adapter host with the same observable contract: native-issued instance IDs and
// nonces, an envelope check on every call, `adapter_stale_instance` for any other instance, and a new instance
// (with an empty page) after a web-process loss. It "renders" by remembering the applied state.
export class FakeNativeAdapter implements NativeAdapterApi {
  n = 0; instanceId = ''; nonce = ''; buildDir = ''; page: DocumentState | null = null; mounts = 0;
  calls: { kind: string; instance: string }[] = [];
  controls: { nodeId: string; value: string | boolean }[] = []; disposed = false;
  restores: { scopeId: string; controls: { nodeId: string }[] }[] = [];
  /** Newer pages name the controls they actually restored. */
  restoreReportsIds = true;
  /** Request kinds that never get an answer, like a hostile page that never settles. */
  hang = new Set<string>();
  disposeCalls = 0; regions: unknown[] = []; offerHost = true; picks: { nodeId: string; bounds: unknown } | null = null; pickMode = false;
  /** Rewrites the next reply, to play a hostile or stale page. */
  tamper: ((reply: Record<string, unknown>) => Record<string, unknown> | string) | null = null;
  /** Replaces the instance in the middle of the next call, as a crash between check and call would. */
  crashDuringNextCall = false;
  private spawn() { this.n++; this.instanceId = `instance-${this.n}`; this.nonce = `nonce-${this.n}`; this.page = null; }
  /** Native code mounts a new instance after the web process ends. */
  crash() { this.spawn(); this.mounts++; }
  async available() { return this.offerHost; }
  async current() { return { instanceId: this.instanceId, nonce: this.nonce }; }
  bundles: unknown[] = [];
  async mount(buildDir: string, bundle?: unknown) { this.bundles.push(bundle); this.buildDir = buildDir; this.disposed = false; this.spawn(); this.mounts++; return { instanceId: this.instanceId, nonce: this.nonce }; }
  async dispose() { this.disposeCalls++; this.disposed = true; this.page = null; }
  async region(rect: unknown) { this.regions.push(rect); }
  async call(envelope: string): Promise<string> {
    const req = JSON.parse(envelope) as { channel: string; nonce: string; instance: string; id: number; kind: string; payload: Record<string, unknown> };
    this.calls.push({ kind: req.kind, instance: req.instance });
    if (this.hang.has(req.kind)) return new Promise<string>(() => {});
    if (this.crashDuringNextCall) { this.crashDuringNextCall = false; this.crash(); }
    if (req.instance !== this.instanceId) throw Object.assign(new Error('That adapter instance is no longer current.'), { code: 'adapter_stale_instance' });
    if (req.nonce !== this.nonce) throw Object.assign(new Error('Adapter nonce mismatch.'), { code: 'adapter_request' });
    const reply = (kind: string, extra: Record<string, unknown> = {}) => ({ channel: req.channel, nonce: req.nonce, instance: req.instance, id: req.id, kind, ...extra });
    const p = req.payload;
    const answer: Record<string, unknown> = (() => {
      switch (req.kind) {
        case 'mount': return reply('ready');
        case 'apply': this.page = p.state as DocumentState; return reply('applied', { revision: this.page.revision, resets: [] });
        case 'capture': return reply('state', { revision: p.revision, controls: this.controls });
        case 'restore': { const snap = p.snapshot as { controls: { nodeId: string }[] }; this.restores.push({ scopeId: p.scopeId as string, controls: snap.controls }); return reply('restored', this.restoreReportsIds ? { nodeIds: snap.controls.map(c => c.nodeId) } : {}); }
        case 'dispose': return reply('disposed');
        case 'resolve': { const id = p.nodeId as string; return reply('resolved', { nodeId: id, bounds: this.page && Object.hasOwn(this.page.nodes, id) ? { x: 10, y: 20, width: 100, height: 30 } : null }); }
        case 'pick': return reply('picked', { nodeId: 'title', bounds: { x: 1, y: 2, width: 3, height: 4 } });
        case 'highlight': return reply('highlighted');
        case 'pickmode': this.pickMode = p.enabled === true; return reply('pickmode', { enabled: this.pickMode });
        case 'takepick': { const taken = this.picks; this.picks = null; return reply('picked', taken ? { nodeId: taken.nodeId, bounds: taken.bounds } : { nodeId: null, bounds: null }); }
        default: return reply('error', { message: 'unknown' });
      }
    })();
    const out = this.tamper ? this.tamper(answer) : answer; this.tamper = null;
    return typeof out === 'string' ? out : JSON.stringify(out);
  }
}
