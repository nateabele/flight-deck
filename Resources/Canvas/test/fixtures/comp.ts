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
