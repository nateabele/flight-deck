// The production TypeScript engine against the production native storage, with no web view.
//
// `NativeHostProcess` spawns the headless native host (scripts/build-canvas-native-host.sh): the real CanvasStorage (SQLite
// journal, blob store, leases, reference checks) behind the real CanvasBridge request handler. `nativeCanvasHost` wraps it
// with the real `createCanvasHost` (src/host/bridge.ts), so a test drives exactly the TS -> bridge codec -> Swift bridge ->
// SQLite path that the shell uses, minus only the WKScriptMessage hop.
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
import { createCanvasHost } from '../../src/host/bridge.ts';
import type { NativeTransport } from '../../src/host/bridge.ts';
import type { CanvasHost, EngineLease } from '../../src/engine/protocol.ts';

const here = dirname(fileURLToPath(import.meta.url));
export const nativeHostBinary = process.env.CANVAS_NATIVE_HOST ?? join(here, '../../../../build/canvas-native-host/host');
export const nativeHostAvailable = existsSync(nativeHostBinary);

export class NativeRefusal extends Error { code: string; constructor(code: string, message: string) { super(`${code}: ${message}`); this.code = code; } }

export class NativeHostProcess {
  root = mkdtempSync(join(tmpdir(), 'canvas-native-'));
  lease: EngineLease = { instanceId: 'engine-a', generation: '1' };
  canvasId: string; documentId: string; sessionId: string;
  private child: ReturnType<typeof spawn>;
  private next = 1;
  private pending = new Map<number, { resolve: (value: string) => void; reject: (error: Error) => void }>();
  constructor(canvasId = 'canvas-a', documentId = 'document-a', sessionId = 'session-a') {
    this.canvasId = canvasId; this.documentId = documentId; this.sessionId = sessionId;
    this.child = spawn(nativeHostBinary, [], { stdio: ['pipe', 'pipe', 'inherit'] });
    createInterface({ input: this.child.stdout!, crlfDelay: Infinity }).on('line', line => {
      const message = JSON.parse(line) as { id: number; ok?: string; error?: { code: string; message: string } };
      const waiting = this.pending.get(message.id); if (!waiting) return; this.pending.delete(message.id);
      if (message.error) waiting.reject(new NativeRefusal(message.error.code, message.error.message)); else waiting.resolve(message.ok ?? '');
    });
  }
  private send(op: string, fields: Record<string, unknown>): Promise<string> {
    const id = this.next++;
    return new Promise((resolve, reject) => { this.pending.set(id, { resolve, reject }); this.child.stdin!.write(JSON.stringify({ id, op, ...fields }) + '\n'); });
  }
  open() { return this.send('open', { root: this.root, canvasId: this.canvasId, documentId: this.documentId, sessionId: this.sessionId, ...this.lease }); }
  /** What the shell would post through `window.webkit.messageHandlers.canvas`. */
  transport: NativeTransport = async message => {
    const reply = JSON.parse(await this.send('bridge', { message: JSON.stringify(message) })) as unknown;
    if (reply && typeof reply === 'object' && 'error' in (reply as object) && typeof (reply as { error: unknown }).error === 'string') {
      const r = reply as { error: string; message: string }; throw new NativeRefusal(r.error, r.message);
    }
    return reply;
  };
  host(): CanvasHost { return createCanvasHost(this.canvasId, this.lease, this.transport); }
  async stats() { return JSON.parse(await this.send('stats', {})) as { lastSeq: number; events: number; snapshot: number | null }; }
  /** The inline archive native storage builds in memory (what `export` returns): its size and digest. */
  async exportInline(path?: string) { return JSON.parse(await this.send('export', path ? { path } : {})) as { bytes: number; sha256: string }; }
  /** The streaming archive writer behind `export --out`, to `path`: bytes written, their digest, head sequence, events and blobs. */
  async exportToFile(path: string) { return JSON.parse(await this.send('archive', { path })) as { bytes: number; sha256: string; lastSeq: number; events: number; blobs: number }; }
  /** A new engine instance: native rotates the lease the way the coordinator does on a restart. */
  async replaceLease(): Promise<EngineLease> {
    const next = { instanceId: `engine-${this.next}`, generation: String(this.next) };
    await this.send('lease', next); this.lease = next; return next;
  }
  close() { this.child.stdin!.end(); this.child.kill(); rmSync(this.root, { recursive: true, force: true }); }
}
