import test from 'node:test';
import assert from 'node:assert/strict';
import { NdjsonDecoder } from '../src/stream/decode.ts';
import type { DecodedEvent } from '../src/stream/decode.ts';

const bytes = (text: string) => new TextEncoder().encode(text);
function feed(decoder: NdjsonDecoder, chunks: Uint8Array[]) {
  const events: DecodedEvent[] = [];
  for (const chunk of chunks) events.push(...decoder.push(chunk));
  return events;
}
const split = (data: Uint8Array, size: number) => Array.from({ length: Math.ceil(data.length / size) }, (_, i) => data.slice(i * size, (i + 1) * size));

test('UTF-8 sequences split across chunks decode only once the line is complete', () => {
  const line = bytes('{"text":"é 😀 日本"}\n');
  // Two-, three- and four-byte sequences each get cut: one byte per chunk.
  const decoder = new NdjsonDecoder(), events: DecodedEvent[] = [], chunks = split(line, 1);
  chunks.forEach((chunk, index) => {
    const out = decoder.push(chunk);
    if (index < chunks.length - 1) assert.deepEqual(out, []);
    events.push(...out);
  });
  assert.equal(events.length, 1);
  assert.equal(events[0].kind, 'record');
  assert.deepEqual((events[0] as { value: unknown }).value, { text: 'é 😀 日本' });
});
test('JSON split mid-token and mid-escape across chunks is reassembled', () => {
  const text = '{"a":"x\\u00e9\\n","n":12345.5e1,"ok":true}\n';
  const whole = feed(new NdjsonDecoder(), [bytes(text)]);
  for (const size of [1, 2, 3, 5, 7]) assert.deepEqual(feed(new NdjsonDecoder(), split(bytes(text), size)), whole, `chunk size ${size}`);
  assert.deepEqual((whole[0] as { value: unknown }).value, { a: 'xé\n', n: 123455, ok: true });
});
test('a partial last record is rejected at end and never becomes a record', () => {
  const decoder = new NdjsonDecoder();
  const events = [...decoder.push(bytes('{"id":"a"}\n{"id":"b"')), ...decoder.end()];
  assert.deepEqual(events.map(e => e.kind), ['record', 'rejected']);
  assert.equal((events[1] as { code: string }).code, 'incomplete');
  assert.equal(events[1].line, 2);
  assert.equal(decoder.buffered, 0);
});
test('a partial UTF-8 sequence at end is incomplete, not replaced with U+FFFD', () => {
  const decoder = new NdjsonDecoder(), full = bytes('{"t":"é"}');
  const events = [...decoder.push(full.slice(0, full.length - 3)), ...decoder.end()];
  assert.deepEqual(events.map(e => e.kind), ['rejected']);
  assert.equal((events[0] as { code: string }).code, 'incomplete');
});
test('malformed complete records are rejected and the records around them survive', () => {
  const events = feed(new NdjsonDecoder(), [bytes('{"id":1}\n{bad json}\n[1,2]\n"str"\n\n{"id":2}\n')]);
  assert.deepEqual(events.map(e => e.kind === 'record' ? 'record' : (e as { code: string }).code),
    ['record', 'invalid_json', 'invalid_record', 'invalid_record', 'empty_line', 'record']);
  assert.deepEqual(events.map(e => e.line), [1, 2, 3, 4, 5, 6]);
});
test('invalid UTF-8 in a complete line is rejected without lossy replacement', () => {
  const bad = new Uint8Array([...bytes('{"t":"'), 0xff, 0xfe, ...bytes('"}\n'), ...bytes('{"ok":1}\n')]);
  const events = feed(new NdjsonDecoder(), [bad]);
  assert.equal((events[0] as { code: string }).code, 'invalid_utf8');
  assert.equal(events[1].kind, 'record');
});
test('a byte-order mark is not silently stripped', () => {
  const events = feed(new NdjsonDecoder(), [new Uint8Array([0xef, 0xbb, 0xbf, ...bytes('{"a":1}\n')])]);
  assert.equal(events[0].kind, 'rejected');
});
test('CRLF line endings are accepted', () => {
  const events = feed(new NdjsonDecoder(), [bytes('{"a":1}\r\n{"b":2}\r\n')]);
  assert.deepEqual(events.map(e => (e as { value: unknown }).value), [{ a: 1 }, { b: 2 }]);
});
test('an oversized line is rejected once, bounded in memory, and the decoder resynchronizes', () => {
  const decoder = new NdjsonDecoder(64), events: DecodedEvent[] = [];
  let peak = 0;
  for (const chunk of [bytes('{"a":"' + 'x'.repeat(40)), bytes('y'.repeat(40)), bytes('z'.repeat(40) + '"}\n'), bytes('{"ok":1}\n')]) {
    events.push(...decoder.push(chunk)); peak = Math.max(peak, decoder.buffered);
  }
  assert.deepEqual(events.map(e => e.kind === 'record' ? 'record' : (e as { code: string }).code), ['oversized', 'record']);
  assert.ok(peak <= 64, `buffered ${peak}`);
  assert.deepEqual(decoder.end(), []);
});
test('an oversized unterminated tail is not reported twice at end', () => {
  const decoder = new NdjsonDecoder(8);
  const events = [...decoder.push(bytes('0123456789')), ...decoder.push(bytes('abc')), ...decoder.end()];
  assert.deepEqual(events.map(e => (e as { code: string }).code), ['oversized']);
});
test('byte-by-byte delivery equals whole-buffer delivery for a mixed stream', () => {
  const text = '{"id":"é"}\n{oops\n{"id":"😀"}\n\n{"id":"end"}';
  const whole = (() => { const d = new NdjsonDecoder(); return [...d.push(bytes(text)), ...d.end()]; })();
  const d = new NdjsonDecoder(), pieces: DecodedEvent[] = [];
  for (const chunk of split(bytes(text), 1)) pieces.push(...d.push(chunk));
  pieces.push(...d.end());
  assert.deepEqual(pieces, whole);
});
test('__proto__ keys survive as own data', () => {
  const [event] = feed(new NdjsonDecoder(), [bytes('{"__proto__":{"x":1},"a":2}\n')]);
  const value = (event as { value: Record<string, unknown> }).value;
  assert.ok(Object.hasOwn(value, '__proto__'));
  assert.equal(Object.getPrototypeOf(value), Object.prototype);
});
