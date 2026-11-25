import test from 'node:test';
import assert from 'node:assert/strict';
import { PlayMode } from '../src/play-mode.ts';
import { screensOf, entryScreenOf, flowsOf, screenPath } from '../src/renderer/flow.ts';
import { openComp, compDocument, declaration, rootProps } from './fixtures/comp.ts';
import type { DocumentState } from '../src/engine/protocol.ts';

// Play mode shows one screen at a time and lets controls work locally. It is the live canvas's own view setting: it never reaches the engine.
test('Play mode talks to the preview only, and the engine, journal and head are untouched by toggling it', async () => {
  const { engine, host } = await openComp();
  await engine.submit(rootProps(engine.state, declaration()));
  const before = { state: engine.state, seq: engine.lastSeq, journal: structuredClone(host.bundle), blobs: host.blobs.size, appends: host.requests.size };
  const sent: unknown[] = [], changes: boolean[] = [];
  const play = new PlayMode(async message => { sent.push(message); return { playing: message.enabled }; }, enabled => changes.push(enabled));
  assert.equal(play.enabled, false);
  assert.equal(await play.toggle(), true); assert.equal(await play.toggle(), false); assert.equal(await play.toggle(), true);
  assert.deepEqual(sent, [{ kind: 'play', enabled: true }, { kind: 'play', enabled: false }, { kind: 'play', enabled: true }]);
  assert.deepEqual(changes, [true, false, true]);
  assert.deepEqual({ state: engine.state, seq: engine.lastSeq, journal: host.bundle, blobs: host.blobs.size, appends: host.requests.size }, before);
});

test('a preview that refuses leaves Play mode where it was', async () => {
  const play = new PlayMode(async () => ({ error: 'preview_timeout' }));
  await assert.rejects(play.toggle(), /preview_timeout/);
  assert.equal(play.enabled, false);
});

const withFlow = (): DocumentState => { const s = compDocument(); Object.assign(s.nodes.root.props, declaration()); s.nodes['home-go'].props.navigate = 'settings'; return s; };
test('the screens, entry, flows and drawn path of a document', () => {
  const state = withFlow();
  assert.deepEqual(screensOf(state), [{ id: 'home', title: 'Home' }, { id: 'settings', title: 'Settings' }]);
  assert.equal(entryScreenOf(state), 'home');
  assert.deepEqual(flowsOf(state), [{ from: 'home-go', to: 'settings' }]);
  assert.deepEqual([...screenPath(state, 'settings')!].sort(), ['root', 'settings', 'settings-name']);
  assert.equal(screenPath(state, 'root'), null);
  assert.throws(() => screenPath(state, 'nope'), /unknown_screen/);
  const plain = compDocument();
  assert.deepEqual(screensOf(plain), [{ id: 'root', title: 'Document' }]); assert.equal(entryScreenOf(plain), 'root');
});
