import { sha256 } from '@noble/hashes/sha2.js';
import { jsonSchema } from './protocol.ts';
import type { Json } from './protocol.ts';
const HEX4 = Array.from({ length: 65536 }, (_, unit) => unit.toString(16).padStart(4, '0'));
const HEX2 = Array.from({ length: 256 }, (_, byte) => byte.toString(16).padStart(2, '0'));
/** Ids, keys and hashes repeat across every event and checkpoint of a journal, so their encodings are remembered (bounded, dropped whole when full). */
const encoded = new Map<string, string>();
const MEMO_LIMIT_CHARS = 256, MEMO_LIMIT_ENTRIES = 100_000;
export function encodeString(v: string): string {
  const known = encoded.get(v);
  if (known !== undefined) return known;
  let units = '';
  for (let i = 0; i < v.length; i++) units += HEX4[v.charCodeAt(i)];
  const text = `s${v.length}:${units}`;
  if (v.length <= MEMO_LIMIT_CHARS) { if (encoded.size >= MEMO_LIMIT_ENTRIES) encoded.clear(); encoded.set(v, text); }
  return text;
}
const scratch = new DataView(new ArrayBuffer(8));
function encode(v: Json): string {
  if (v === null) return 'n';
  if (typeof v === 'boolean') return v ? 't' : 'f';
  if (typeof v === 'number') {
    scratch.setFloat64(0, Object.is(v, -0) ? 0 : v, false);
    let out = 'd'; for (let i = 0; i < 8; i++) out += HEX2[scratch.getUint8(i)];
    return out;
  }
  if (typeof v === 'string') return encodeString(v);
  if (Array.isArray(v)) { let out = `a${v.length}:`; for (const item of v) out += encode(item); return out; }
  const keys = Object.keys(v).sort();
  let out = `o${keys.length}:`; for (const key of keys) out += encodeString(key) + encode(v[key]);
  return out;
}
// FD-C14N-1 avoids host JSON printers: doubles and UTF-16 units have exact bytes.
export function canonical(value: Json): string {
  jsonSchema.parse(value);
  return encode(value);
}
/**
 * `canonical` for a value that already came out of a schema (an event envelope, a parsed command): it is JSON by construction, so the
 * validation pass over it is skipped. The bytes are the same; only a value that is not JSON (which `canonical` refuses) is treated differently.
 */
export const canonicalTrusted = (value: Json): string => encode(value);
export function sha256Hex(text: string): string {
  let out = ''; for (const byte of sha256(new TextEncoder().encode(text))) out += HEX2[byte];
  return out;
}
export function hashJsonTrusted(value: Json): string { return sha256Hex(encode(value)); }
export function hashJson(value: Json): string {
  return sha256Hex(canonical(value));
}
// The tree hash is the hash of the canonical encoding of the nested subtree, so it cannot be a Merkle combination of child
// hashes; it is computed from cached per-node encodings instead (see tree.ts), with the same bytes.
export { hashScope } from './tree.ts';
