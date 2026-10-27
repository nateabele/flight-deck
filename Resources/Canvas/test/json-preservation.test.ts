import test from 'node:test';
import assert from 'node:assert/strict';
import { jsonSchema, commandSchema, documentSchema, appendRequestSchema } from '../src/engine/protocol.ts';
import type { Command, Json } from '../src/engine/protocol.ts';
import { hashJson, hashScope } from '../src/engine/hash.ts';
import { reduce } from '../src/engine/reduce.ts';
import { prepareMutation, decodeEvent, replay } from '../src/engine/events.ts';
import { descendants, CanvasError } from '../src/engine/model.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
const json = () => JSON.parse('{"__proto__":{"nested":[{"__proto__":{"value":1},"constructor":2}]},"constructor":{"prototype":3},"toString":4,"normal":2}');
test('JSON and authored props preserve prototype-named keys at every nesting level', () => {
  const original = json();
  const parsed = jsonSchema.parse(original);
  assert.deepEqual(parsed, original);
  assert.equal(Object.hasOwn(parsed as object, '__proto__'), true);
  assert.equal(Object.getPrototypeOf(parsed), Object.prototype);
  assert.notEqual(parsed, original);
  const old = pageFixture(), command = setPropsCommand(old, 'sidebar', original);
  assert.deepEqual(commandSchema.parse(command), command);
  const next = reduce(old, command);
  assert.deepEqual(next.nodes.sidebar.props, { ...old.nodes.sidebar.props, ...original });
  assert.deepEqual(next.nodes.sidebar.props.__proto__, original.__proto__);
  original.__proto__.nested[0].__proto__.value = 99;
  assert.equal(((next.nodes.sidebar.props.__proto__ as { nested: Json[] }).nested[0] as { __proto__: { value: number } }).__proto__.value, 1);
  assert.equal(Object.getPrototypeOf(next.nodes.sidebar.props), Object.prototype);
  assert.equal(Object.hasOwn(Object.prototype, 'nested'), false);
});
test('opaque append parsing preserves original command fingerprint and event body', () => {
  const state = pageFixture(), command = setPropsCommand(state, 'sidebar', json());
  const body = prepareMutation(state, command, { canvasId: 'canvas-a', sessionId: 'session-a' });
  const request = { canvasId: 'canvas-a', lease: { instanceId: 'a', generation: '1' }, requestId: command.eventId,
    command, requestHash: hashJson(command), expectedSeq: 0, events: [{ body }], snapshot: null, blobRefs: [], deliveries: [] };
  const parsed = appendRequestSchema.parse(JSON.parse(JSON.stringify(request)));
  assert.equal(hashJson(parsed.command), request.requestHash);
  assert.deepEqual(parsed.command, request.command);
  assert.deepEqual(parsed.events[0].body, request.events[0].body);
});
test('__proto__ node survives insert, edit, snapshot, decoded event and replay', () => {
  const initial = pageFixture();
  const command: Command = { ...setPropsCommand(initial, 'page', {}), operations: [{ op: 'insert', parentId: 'page', beforeId: null,
    node: { id: '__proto__', type: 'VStack', props: json(), children: [] } }] };
  const event = decodeEvent({ ...prepareMutation(initial, command, { canvasId: 'canvas-a', sessionId: 'session-a' }), seq: 1 });
  assert.deepEqual(event.payload, command);
  const inserted = reduce(initial, command);
  assert.equal(Object.hasOwn(inserted.nodes, '__proto__'), true);
  const edit = { ...setPropsCommand(inserted, 'sidebar', { width: 240 }), eventId: 'unrelated', transactionId: 'unrelated' };
  const next = reduce(inserted, edit);
  const snapshot = documentSchema.parse(JSON.parse(JSON.stringify(next)));
  assert.deepEqual(snapshot, next);
  assert.equal(Object.hasOwn(snapshot.nodes, '__proto__'), true);
  assert.equal(hashScope(snapshot, 'page'), hashScope(next, 'page'));
  assert.deepEqual(replay(initial, [JSON.parse(JSON.stringify(event))]).state, inserted);
  const second = { ...prepareMutation(inserted, edit, { canvasId: 'canvas-a', sessionId: 'session-a' }), seq: 2 };
  assert.deepEqual(replay(initial, [event, second]).state, snapshot);
  assert.deepEqual(reduce(snapshot, setPropsCommand(snapshot, '__proto__', { edited: true })).nodes.__proto__.props,
    { ...json(), edited: true });
});
test('inherited prototype names never masquerade as missing node identities', () => {
  for (const name of ['__proto__', 'constructor', 'toString']) {
    assert.throws(() => descendants(pageFixture(), name), (e: unknown) => e instanceof CanvasError && e.code === 'missing-node');
    assert.throws(() => hashScope(pageFixture(), name), /invalid scope graph/);
  }
});
test('prototype-named node dictionaries survive later commands and snapshot parsing', () => {
  for (const nodeId of ['__proto__', 'constructor', 'prototype', 'toString', 'hasOwnProperty']) {
    const initial = pageFixture();
    const inserted = reduce(initial, { ...setPropsCommand(initial, 'page', {}), operations: [{ op: 'insert', parentId: 'page', beforeId: null,
      node: { id: nodeId, type: 'VStack', props: {}, children: [] } }] });
    const next = reduce(inserted, setPropsCommand(inserted, 'sidebar', { width: 240 }));
    const snapshot = documentSchema.parse(JSON.parse(JSON.stringify(next)));
    assert.equal(Object.hasOwn(snapshot.nodes, nodeId), true);
    assert.deepEqual(snapshot, next);
    assert.equal(hashScope(snapshot, nodeId), hashScope(inserted, nodeId));
  }
});
