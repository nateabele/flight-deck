import type { Json } from '../engine/protocol.ts';
// Byte-level NDJSON framing. A record exists only once its newline has arrived, so a
// partial line or a partial UTF-8 sequence can never reach the engine. Bytes are split
// on 0x0A before any text decoding (that byte never occurs inside a UTF-8 sequence).
export const MAX_LINE_BYTES = 1024 * 1024;
export type RejectionCode = 'invalid_utf8' | 'invalid_json' | 'invalid_record' | 'empty_line' | 'oversized' | 'incomplete';
export type DecodedEvent =
  | { kind: 'record'; line: number; value: { [key: string]: Json }; bytes: number }
  | { kind: 'rejected'; line: number; code: RejectionCode; message: string };
const utf8 = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true });
export class NdjsonDecoder {
  private pieces: Uint8Array[] = [];
  private length = 0;
  private line = 1;
  private discarding = false;
  private limit: number;
  constructor(limit = MAX_LINE_BYTES) { this.limit = limit; }
  /** Bytes held for the unfinished line; never above the limit. */
  get buffered() { return this.length; }
  push(chunk: Uint8Array): DecodedEvent[] {
    const events: DecodedEvent[] = [];
    let start = 0;
    while (start <= chunk.length) {
      const newline = chunk.indexOf(10, start);
      const end = newline < 0 ? chunk.length : newline;
      this.take(chunk.subarray(start, end), events);
      if (newline < 0) break;
      this.finish(events);
      start = newline + 1;
    }
    return events;
  }
  /** Closes the stream. An unfinished line is rejected, never applied. */
  end(): DecodedEvent[] {
    const events: DecodedEvent[] = [];
    if (!this.discarding && this.length > 0) events.push({ kind: 'rejected', line: this.line, code: 'incomplete', message: 'stream ended inside a record (newline required)' });
    this.reset();
    return events;
  }
  private take(piece: Uint8Array, events: DecodedEvent[]) {
    if (this.discarding || piece.length === 0) return;
    if (this.length + piece.length > this.limit) {
      events.push({ kind: 'rejected', line: this.line, code: 'oversized', message: `record exceeds ${this.limit} bytes` });
      this.pieces = []; this.length = 0; this.discarding = true; return;
    }
    this.pieces.push(piece.slice()); this.length += piece.length;
  }
  private finish(events: DecodedEvent[]) {
    const line = this.line;
    const wasDiscarding = this.discarding;
    const bytes = this.pieces.length === 1 ? this.pieces[0] : this.join();
    this.reset(); this.line = line + 1;
    if (wasDiscarding) return;
    events.push(this.decode(line, bytes.at(-1) === 13 ? bytes.subarray(0, bytes.length - 1) : bytes));
  }
  private decode(line: number, bytes: Uint8Array): DecodedEvent {
    const reject = (code: RejectionCode, message: string): DecodedEvent => ({ kind: 'rejected', line, code, message });
    if (bytes.length === 0) return reject('empty_line', 'blank line');
    let text: string;
    try { text = utf8.decode(bytes); } catch { return reject('invalid_utf8', 'record is not valid UTF-8'); }
    let value: unknown;
    try { value = JSON.parse(text); } catch (error) { return reject('invalid_json', String((error as Error).message)); }
    if (value === null || typeof value !== 'object' || Array.isArray(value)) return reject('invalid_record', 'each record must be a JSON object');
    return { kind: 'record', line, value: value as { [key: string]: Json }, bytes: bytes.length };
  }
  private join() {
    const bytes = new Uint8Array(this.length); let at = 0;
    for (const piece of this.pieces) { bytes.set(piece, at); at += piece.length; }
    return bytes;
  }
  private reset() { this.pieces = []; this.length = 0; this.discarding = false; }
}
