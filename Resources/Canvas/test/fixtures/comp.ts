import { CanvasEngine } from '../../src/engine/commit.ts';
import { createDocument } from '../../src/engine/model.ts';
import { MemoryCanvasHost } from './host.ts';
import type { Command, DocumentState, Json } from '../../src/engine/protocol.ts';
import { readFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
// Task 10: screens and viewports are declared in the root props, validated by the engine, and captured by checkpoints.
export const phone = { id: 'phone', profile: 'iPhone 15', width: 390, height: 844 };
export const desktop = { id: 'desktop', profile: 'macOS-15-v2', width: 1000, height: 700 };
export function compDocument(): DocumentState {
  const s = createDocument('comp-doc');
  const add = (id: string, type: string, props: Record<string, Json>, parent: string) => { s.nodes[id] = { id, type, props, children: [] }; s.nodes[parent].children.push(id); };
  add('home', 'VStack', { padding: 16, gap: 8 }, 'root');
  add('home-title', 'Text', { text: 'Welcome', style: 'title' }, 'home');
  add('home-go', 'Button', { title: 'Continue', role: 'default' }, 'home');
  add('settings', 'VStack', { padding: 16 }, 'root');
  add('settings-name', 'TextField', { accessibilityLabel: 'Name', value: 'Ada', placeholder: 'Your name' }, 'settings');
  return s;
}
export const declaration = (extra: Record<string, Json> = {}): Record<string, Json> => ({
  screens: [{ id: 'home', label: 'Home' }, { id: 'settings', label: 'Settings' }], viewports: [phone, desktop], defaultScreen: 'home', defaultViewport: 'phone', ...extra });
let counter = 0;
export function rootProps(state: DocumentState, set: Record<string, Json>, unset: string[] = []): Command {
  counter += 1;
  return { eventId: `declare-${counter}`, actorId: 'producer', scopeId: 'root', branchId: state.branchId, baseRevision: state.revision, transactionId: `declare-tx-${counter}`,
    operations: [{ op: 'setProps', nodeId: 'root', set, unset }] };
}
export async function openComp(host = new MemoryCanvasHost(), initial = compDocument(), extra: Record<string, unknown> = {}) {
  host.seed(initial);
  const engine = await CanvasEngine.open(host, 'canvas-a', { lease: host.lease, initial, sessionId: 'session-a', ...extra } as never);
  return { host, engine, initial };
}
// The real production kit bytes, read the way native hands them to the shell.
const production = fileURLToPath(new URL('../../production/', import.meta.url));
export const productionReader = async (file: string) => new Uint8Array(await readFile(production + file));
export async function openPinned(host = new MemoryCanvasHost(), initial = compDocument()) {
  return openComp(host, initial, { resourceReader: productionReader });
}
export async function checkpoint(engine: CanvasEngine, checkpointId: string, eventId = `cp-${checkpointId}`) {
  return engine.submit({ kind: 'checkpoint.create', eventId, actorId: 'producer', checkpointId, scopeId: 'root', expectedRevision: engine.state.revision, label: checkpointId, parentCheckpointId: null, capture: null });
}

// A retained checkpoint as an older build stored it, over the real production kit bytes with one thing changed.
import { captureCheckpoint, loadCheckpoint } from '../../src/engine/checkpoints.ts';
import { bundledResourceDefinitions, resourceDependencyHash } from '../../src/kit/resources.ts';
import { KIT_VERSION, RENDERER_VERSION, PROFILE_IDS } from '../../src/kit/catalog.ts';
import { hashBytes } from '../../src/host/storage.ts';
export async function retained(options: { renderer?: string; tamperProfile?: boolean } = {}) {
  const files = new Map<string, Uint8Array>();
  for (const d of bundledResourceDefinitions) files.set(d.file, await productionReader(d.file));
  if (options.tamperProfile) files.set('macOS-15-v2.json', new TextEncoder().encode(new TextDecoder().decode(files.get('macOS-15-v2.json')!) + ' '));
  const rendererVersion = options.renderer ?? RENDERER_VERSION;
  const resources = bundledResourceDefinitions.map(d => {
    const bytes = files.get(d.file)!, metadata = { resourceId: d.resourceId, version: d.resourceId === 'builtin.renderer' ? rendererVersion : d.version, kind: d.kind, dependencies: [] };
    const pin = { file: d.file, blobHash: hashBytes(bytes), byteLength: bytes.length, resource: metadata };
    return { ...pin, resource: { ...metadata, hash: resourceDependencyHash(pin) } };
  });
  const manifest = { schemaVersion: 1, kitVersion: KIT_VERSION, rendererVersion, profiles: Object.fromEntries(PROFILE_IDS.map(p => [p, 'builtin.profile.' + p])), resources };
  const state = compDocument(); Object.assign(state.nodes.root.props, declaration());
  const prepared = captureCheckpoint(state, 'root', { id: 'pinned', label: 'pinned', parentCheckpointId: null, seq: 1, dependencies: { schemaVersion: 1, resources: [], actions: [], kit: manifest as never, nodeReferences: [] } });
  const blobs = new Map([...prepared.blobs.map(b => [b.hash, b.bytes] as const), ...resources.map(r => [r.blobHash, files.get(r.file)!] as const)]);
  const read = async (hash: string) => blobs.get(hash)!;
  return { hydrated: await loadCheckpoint(prepared.checkpoint, read), read };
}
