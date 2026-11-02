import test from 'node:test';
import assert from 'node:assert/strict';
import { canonical, canonicalTrusted, hashJson, hashJsonTrusted, sha256Hex, encodeString } from '../src/engine/hash.ts';
import { chainDigest } from '../src/engine/events.ts';
import { sha256 } from '@noble/hashes/sha2.js';
import { oracleCanonical } from './fixtures/oracle.ts';
import type { Json } from '../src/engine/protocol.ts';
// The faster canonical encoder (string memo, hex tables, no validation pass for values a schema already produced) must write the same bytes.
function rng(seed: number) { let s = seed >>> 0; return () => { s = (s + 0x6D2B79F5) >>> 0; let t = s; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; }; }
function value(next: () => number, depth = 0): Json {
  const roll = next();
  if (roll < 0.1) return null; if (roll < 0.2) return next() < 0.5;
  if (roll < 0.4) return [0, -0, 1, -1, 0.1, 1e300, -1e-300, 2 ** 53, 123456789.123, Math.floor(next() * 1e6) / 7][Math.floor(next() * 10)];
  if (roll < 0.65 || depth > 3) { let text = ''; for (let i = 0, n = Math.floor(next() * 12); i < n; i++) text += String.fromCharCode(next() < 0.2 ? 0xd800 + Math.floor(next() * 0x800) : next() < 0.3 ? 0x80 + Math.floor(next() * 0xff00) : 32 + Math.floor(next() * 95)); return text; }
  if (roll < 0.8) return Array.from({ length: Math.floor(next() * 5) }, () => value(next, depth + 1));
  const out: Record<string, Json> = {};
  for (let i = 0, n = Math.floor(next() * 5); i < n; i++) Object.defineProperty(out, next() < 0.1 ? '__proto__' : `k${Math.floor(next() * 9)}é`, { value: value(next, depth + 1), enumerable: true, writable: true, configurable: true });
  return out;
}
test('canonical, canonicalTrusted and the hashes equal the previous encoder on 5,000 random JSON values, including repeated strings through the memo', () => {
  const next = rng(11);
  for (let i = 0; i < 5000; i++) {
    const v = value(next), expected = oracleCanonical(v);
    assert.equal(canonical(v), expected); assert.equal(canonicalTrusted(v), expected);
    assert.equal(hashJson(v), Array.from(sha256(new TextEncoder().encode(expected)), b => b.toString(16).padStart(2, '0')).join(''));
    assert.equal(hashJsonTrusted(v), hashJson(v));
  }
  for (const s of ['', 'a', 'x'.repeat(256), 'x'.repeat(257), '\ud800', 'id-1', 'id-1']) assert.equal(encodeString(s), oracleCanonical(s));
  assert.equal(sha256Hex('abc'), 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
});
test('the untrusted path still refuses what is not JSON, and the memo survives being filled past its bound', () => {
  assert.throws(() => canonical({ a: NaN } as unknown as Json)); assert.throws(() => canonical({ a: undefined } as unknown as Json)); assert.throws(() => canonical(Object.create({ inherited: 1 })));
  for (let i = 0; i < 110_000; i++) encodeString(`bulk-${i}`);
  assert.equal(encodeString('bulk-5'), oracleCanonical('bulk-5')); assert.equal(encodeString('after'), oracleCanonical('after'));
});
test('the journal digest chain is the hash of the hash of the event, as it always was', () => {
  const chain = chainDigest('0'.repeat(64), { seq: 1, kind: 'diagnostic', schemaVersion: 1, canvasId: 'c', documentId: 'd', sessionId: 's', eventId: 'e', actorId: 'a', scopeId: 'root', branchId: 'main', baseRevision: 'r', revision: 'r', transactionId: 't', payload: { code: 'x', explanation: 'y' } } as never);
  assert.equal(chain, hashJson({ previous: '0'.repeat(64), event: hashJson({ seq: 1, kind: 'diagnostic', schemaVersion: 1, canvasId: 'c', documentId: 'd', sessionId: 's', eventId: 'e', actorId: 'a', scopeId: 'root', branchId: 'main', baseRevision: 'r', revision: 'r', transactionId: 't', payload: { code: 'x', explanation: 'y' } }) }));
});
