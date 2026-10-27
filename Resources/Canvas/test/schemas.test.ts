import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { canonical, hashJson } from '../src/engine/hash.ts';
import { jsonSchema, commandSchema, nodeSchema, resourceReferenceSchema, actionReferenceSchema, feedbackSchema, appendRequestSchema, recoveryBundleSchema, versionedSchema } from '../src/engine/protocol.ts';
import { decodeEvent } from '../src/engine/events.ts';
import { pageFixture, setPropsCommand } from './fixtures/page.ts';
const fixture = (name: string) => JSON.parse(readFileSync(new URL(`./fixtures/${name}`, import.meta.url), 'utf8'));
test('strict semantic schemas reject unknown keys, invalid text and nonfinite JSON', () => {
  const command = setPropsCommand(pageFixture(), 'sidebar', {});
  assert.throws(() => commandSchema.parse({ ...command, nativePermission: true }));
  assert.throws(() => commandSchema.parse({ ...command, operations: [{ op: 'setProps', nodeId: 'sidebar', set: { width: Infinity }, unset: [] }] }));
  assert.throws(() => nodeSchema.parse({ id: 't', type: 'text', props: { text: 'x' }, children: ['child'] }));
  assert.throws(() => resourceReferenceSchema.parse({ resourceId: 'asset', version: '1', hash: 'missing' }));
  assert.throws(() => actionReferenceSchema.parse({ actionId: 'send', version: '1', executable: 'shell' }));
  assert.throws(() => feedbackSchema.parse({ threadId: 't', nodeId: 'n', text: 'x', status: 'open' }));
  const valid = { schemaVersion: 1, engineVersion: 'canvas-engine-1', kind: 'command', value: command };
  assert.deepEqual(versionedSchema('command').parse(valid), valid);
  assert.throws(() => versionedSchema('command').parse({ ...valid, schemaVersion: 2 }));
});
test('shared native append and recovery fixtures decode versioned opaque bodies', () => {
  const append = appendRequestSchema.parse(fixture('native-append-v1.json'));
  assert.equal(hashJson(append.command), append.requestHash);
  assert.deepEqual(append, fixture('native-append-v1.json'));
  assert.deepEqual(recoveryBundleSchema.parse(fixture('native-recovery-v1.json')), fixture('native-recovery-v1.json'));
  const recovery = recoveryBundleSchema.parse(fixture('native-recovery-v1.json'));
  const event = decodeEvent({ ...(recovery.events[0].body as object), seq: recovery.events[0].seq });
  assert.equal(event.documentId, 'document-a');
  assert.equal(event.seq, 1);
  assert.throws(() => decodeEvent({ ...event, schemaVersion: 99 }));
  assert.equal(Object.hasOwn(append.events[0].body as object, 'seq'), false);
});
test('canonical vectors match exact ASCII bytes and independent SHA256', () => {
  for (const vector of fixture('canonical-v1.json').vectors) {
    assert.equal(canonical(vector.value), vector.canonical, vector.name);
    assert.deepEqual(jsonSchema.parse(vector.value), vector.value, vector.name);
    assert.equal(hashJson(jsonSchema.parse(vector.value)), vector.sha256, vector.name);
    assert.equal(hashJson(vector.value), vector.sha256, vector.name);
    assert.equal(createHash('sha256').update(vector.canonical, 'ascii').digest('hex'), vector.sha256);
  }
});
