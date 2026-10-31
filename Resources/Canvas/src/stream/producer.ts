import { z } from 'zod';
import type { Json } from '../engine/protocol.ts';
import type { CanvasEngine } from '../engine/commit.ts';
import { CanvasError } from '../engine/model.ts';
import { hashJson } from '../engine/hash.ts';
import { NdjsonDecoder, MAX_LINE_BYTES } from './decode.ts';
import type { DecodedEvent } from './decode.ts';
import { expandRecord, expandStagesRecord, parseCompactRecord } from './compact.ts';
import type { Stage } from './compact.ts';
// One stream is many small valid transactions. Each record commits durably, and renders,
// before the next is read. Nothing is queued without bound: a chunk is only accepted once
// the previous chunk's records are settled, so the producer waits (backpressure).
export type StreamHost = {
  head(): { revision: string; branchId: string; rootId: string };
  /** The committed event for a record ID, from the journal. Used so a retry reuses its original base. */
  committed(eventId: string): { seq: number; baseRevision: string; branchId: string; revision: string } | undefined;
  /** Commits one engine command and renders the result. Throws a refusal; never acknowledges uncommitted work. */
  commit(command: Json): Promise<{ firstSeq: number; lastSeq: number; duplicate: boolean; revision: string; rendered?: Json }>;
  /**
   * Journals the binding of a staged record's parent ID to the hash of its complete original record.
   * The same ID and hash answer as a duplicate; the same ID with another hash is refused as `duplicate`.
   */
  bind(eventId: string, intentHash: string): Promise<{ firstSeq: number; lastSeq: number; duplicate: boolean }>;
};
/** The standard binding: a journaled diagnostic keyed by the parent record ID. Retries reuse the engine's own request-hash dedup. */
export function engineBind(engine: Pick<CanvasEngine, 'submitMetadata' | 'head'>): StreamHost['bind'] {
  return async (eventId, intentHash) => {
    const ack = await engine.submitMetadata({ eventId, actorId: 'producer', scopeId: engine.head.rootId, transactionId: eventId, kind: 'diagnostic', payload: { code: 'stream.stages', explanation: intentHash } });
    return { firstSeq: ack.firstSeq, lastSeq: ack.lastSeq, duplicate: ack.duplicate };
  };
}
export type RecordResult =
  | { line: number; status: 'committed'; eventId: string; firstSeq: number; lastSeq: number; duplicate: boolean; revision: string; rendered?: Json; stage?: Stage }
  | { line: number; status: 'rejected'; code: string; message: string }
  | { line: number; status: 'refused'; eventId?: string; code: string; message: string; stage?: Stage }
  | { line: number; status: 'halted'; code: 'stream_halted'; message: string };
export type StreamState = 'open' | 'halted' | 'closing' | 'closed';
export type StreamCounts = { committed: number; rejected: number; refused: number; halted: number };
export type StreamReply = { results: RecordResult[]; pending: number; state: StreamState; counts: StreamCounts };
export type SessionOptions = { maxCommitsPerCall?: number; maxLineBytes?: number; actorId?: string };
// A refusal that concerns only this record. Anything else (a stale base, an uncertain
// append, a storage or lease problem) halts the stream: later records were composed
// against a head that is no longer true, and the producer must resynchronize explicitly.
const recordLevel = new Set(['invalid_command', 'invalid_compact', 'scope', 'missing-node', 'identity', 'cycle', 'root', 'type', 'missing-anchor', 'ownership', 'duplicate', 'missing-version', 'restore-conflict']);
function refusalOf(error: unknown) {
  const e = error as { code?: unknown; name?: string; message?: string };
  const code = typeof e?.code === 'string' ? e.code : e?.name === 'ZodError' ? 'invalid_command' : 'engine_error';
  return { code, message: e?.name === 'ZodError' ? 'command failed schema validation' : String(e?.message ?? error) };
}
type QueueEvent = DecodedEvent | (Extract<DecodedEvent, { kind: 'record' }> & { stage: Stage });
export class StreamSession {
  private host: StreamHost;
  private decoder: NdjsonDecoder;
  private queue: QueueEvent[] = [];
  private expected: string;
  private budget: number;
  private actorId: string;
  private ended = false;
  private halted = false;
  private done = false;
  readonly counts: StreamCounts = { committed: 0, rejected: 0, refused: 0, halted: 0 };
  constructor(host: StreamHost, options: SessionOptions = {}) {
    this.host = host; this.decoder = new NdjsonDecoder(options.maxLineBytes ?? MAX_LINE_BYTES);
    this.budget = Math.max(1, options.maxCommitsPerCall ?? 8); this.actorId = options.actorId ?? 'producer';
    // The explicit last-acknowledged head. A concurrent writer moves the journal head
    // away from it, and the next record is then refused rather than rebased.
    this.expected = host.head().revision;
  }
  get pending() { return this.queue.length; }
  get state(): StreamState { return this.done ? 'closed' : this.ended ? 'closing' : this.halted ? 'halted' : 'open'; }
  async write(chunk: Uint8Array): Promise<StreamReply> {
    this.requireOpen();
    if (this.queue.length) throw new CanvasError('stream_backpressure', 'previous records are still pending; drain before sending more');
    this.queue.push(...this.decoder.push(chunk));
    return this.run();
  }
  async drain(): Promise<StreamReply> {
    if (this.done) throw new CanvasError('stream_closed', 'stream is closed');
    return this.run();
  }
  async end(): Promise<StreamReply> {
    if (this.done) return this.reply([]);
    if (!this.ended) { this.queue.push(...this.decoder.end()); this.ended = true; }
    return this.run();
  }
  /** Disconnect: drop the unfinished record and any unprocessed work. Committed records stay committed. */
  abort() { this.queue = []; this.decoder.end(); this.ended = true; this.done = true; }
  private requireOpen() { if (this.done || this.ended) throw new CanvasError('stream_closed', 'stream is closed'); }
  private reply(results: RecordResult[]): StreamReply { return { results, pending: this.queue.length, state: this.state, counts: { ...this.counts } }; }
  private async run(): Promise<StreamReply> {
    const results: RecordResult[] = [];
    let commits = 0;
    while (this.queue.length && commits < this.budget) {
      const event = this.queue.shift()!;
      if (event.kind === 'rejected') { this.counts.rejected++; results.push({ line: event.line, status: 'rejected', code: event.code, message: event.message }); continue; }
      if (this.halted) { this.counts.halted++; results.push({ line: event.line, status: 'halted', code: 'stream_halted', message: 'an earlier record was refused with an uncertain or stale base; open a new stream and resend from the first unacknowledged record ID' }); continue; }
      // A `stages` record expands, in place, into small records that commit one by one.
      if (!('stage' in event) && Object.hasOwn(event.value, 'stages')) {
        let expanded: ReturnType<typeof expandStagesRecord>;
        try { expanded = expandStagesRecord(event.value); }
        catch (error) { this.counts.rejected++; results.push({ line: event.line, status: 'rejected', code: 'invalid_compact', message: refusalOf(error).message }); continue; }
        // The parent ID is bound to the whole original record before its first child commits, so a
        // retry can resume it but never splice different content into an acknowledged prefix.
        const parent = String(event.value.id);
        commits++;
        try { await this.host.bind(parent, hashJson(event.value)); }
        catch (error) {
          const { code, message } = refusalOf(error);
          if (!recordLevel.has(code)) this.halted = true;
          this.counts.refused++; results.push({ line: event.line, status: 'refused', eventId: parent, code, message });
          continue;
        }
        this.queue.unshift(...expanded.map(({ stage, record }) => ({ kind: 'record' as const, line: event.line, value: record as unknown as Extract<DecodedEvent, { kind: 'record' }>['value'], bytes: event.bytes, stage })));
        continue;
      }
      commits++;
      results.push(await this.process(event));
    }
    if (this.ended && !this.queue.length) this.done = true;
    return this.reply(results);
  }
  private async process(event: Extract<DecodedEvent, { kind: 'record' }> & { stage?: Stage }): Promise<RecordResult> {
    const { line, value } = event, stage = event.stage ? { stage: event.stage } : {};
    let command: Json, prior: ReturnType<StreamHost['committed']> = undefined;
    if (Object.hasOwn(value, 'ops')) {
      try {
        const record = parseCompactRecord(value);
        prior = this.host.committed(record.id);
        const head = this.host.head();
        // A record already in the journal re-derives from its ORIGINAL base, so a retry
        // hashes identically and the engine answers with the original acknowledgment.
        command = expandRecord(record, { actorId: this.actorId, scopeId: head.rootId, branchId: prior?.branchId ?? head.branchId, baseRevision: prior?.baseRevision ?? this.expected }) as unknown as Json;
      } catch (error) {
        this.counts.rejected++;
        const { code, message } = refusalOf(error);
        return { line, status: 'rejected', code: code === 'engine_error' ? 'invalid_compact' : code, message };
      }
    } else command = value;
    const eventId = typeof (command as { eventId?: unknown }).eventId === 'string' ? (command as { eventId: string }).eventId : undefined;
    try {
      const ack = await this.host.commit(command);
      const revision = ack.duplicate && prior ? prior.revision : ack.revision;
      this.expected = revision; this.counts.committed++;
      return { line, status: 'committed', eventId: eventId ?? '', firstSeq: ack.firstSeq, lastSeq: ack.lastSeq, duplicate: ack.duplicate, revision, ...(ack.rendered !== undefined ? { rendered: ack.rendered } : {}), ...stage };
    } catch (error) {
      const { code, message } = refusalOf(error);
      if (!recordLevel.has(code)) this.halted = true;
      this.counts.refused++;
      return { line, status: 'refused', ...(eventId ? { eventId } : {}), code, message, ...stage };
    }
  }
}
// The wire envelope between the native host and the shell. Native only bounds it; every
// interpretation happens here. `seq` makes a retried chunk idempotent.
export const MAX_CHUNK_BASE64 = 32768;
const envelopeSchema = z.strictObject({ v: z.literal(1), stream: z.string().regex(/^[\w.-]{1,64}$/), seq: z.number().int().min(1).max(1_000_000_000),
  data: z.string().max(MAX_CHUNK_BASE64).regex(/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/).optional(),
  end: z.literal(true).optional(), drain: z.literal(true).optional(), abort: z.literal(true).optional() })
  .refine(e => [e.data, e.end, e.drain, e.abort].filter(v => v !== undefined).length === 1, 'exactly one of data, end, drain or abort');
type Envelope = z.infer<typeof envelopeSchema>;
type Entry = { session: StreamSession; seq: number; fingerprint: string; last?: WireReply; touched: number };
export type WireReply = StreamReply & { v: 1; stream: string; seq: number };
export class StreamRegistry {
  private streams = new Map<string, Entry>();
  private factory: () => StreamHost;
  private idleMs: number;
  private maxStreams: number;
  private now: () => number;
  private session: SessionOptions;
  constructor(factory: () => StreamHost, options: { idleMs?: number; maxStreams?: number; now?: () => number; session?: SessionOptions } = {}) {
    this.factory = factory; this.idleMs = options.idleMs ?? 60_000; this.maxStreams = options.maxStreams ?? 4; this.now = options.now ?? Date.now; this.session = options.session ?? {};
  }
  /** Drops idle streams. The producer is presumed disconnected; partial records are discarded. */
  private sweep() {
    for (const [id, entry] of this.streams) if (this.now() - entry.touched > this.idleMs) { entry.session.abort(); this.streams.delete(id); }
  }
  async handle(input: unknown): Promise<WireReply> {
    this.sweep();
    const parsed = envelopeSchema.safeParse(input);
    if (!parsed.success) throw new CanvasError('stream_envelope', parsed.error.issues[0]?.message ?? 'invalid stream envelope');
    const env: Envelope = parsed.data;
    let entry = this.streams.get(env.stream);
    if (!entry) {
      if (env.seq !== 1) throw new CanvasError('stream_unknown', 'stream is unknown or expired; resend unacknowledged records with the same IDs in a new stream');
      for (const [id, other] of this.streams) if (this.streams.size >= this.maxStreams && other.session.state === 'closed') this.streams.delete(id);
      if (this.streams.size >= this.maxStreams) throw new CanvasError('stream_limit', 'too many open canvas streams');
      entry = { session: new StreamSession(this.factory(), this.session), seq: 0, fingerprint: '', touched: this.now() };
      this.streams.set(env.stream, entry);
    }
    const fingerprint = JSON.stringify(env);
    if (env.seq === entry.seq && entry.last) {
      if (fingerprint !== entry.fingerprint) throw new CanvasError('stream_sequence', 'sequence number reused with different content');
      return entry.last;
    }
    if (env.seq !== entry.seq + 1) throw new CanvasError('stream_sequence', `expected sequence ${entry.seq + 1}`);
    entry.touched = this.now();
    let reply: StreamReply;
    if (env.abort) { entry.session.abort(); this.streams.delete(env.stream); reply = { results: [], pending: 0, state: 'closed', counts: { ...entry.session.counts } }; }
    else if (env.end) reply = await entry.session.end();
    else if (env.drain) reply = await entry.session.drain();
    else reply = await entry.session.write(decodeBase64(env.data!));
    const wire: WireReply = { v: 1, stream: env.stream, seq: env.seq, ...reply };
    entry.seq = env.seq; entry.fingerprint = fingerprint; entry.last = wire; entry.touched = this.now();
    return wire;
  }
}
function decodeBase64(data: string): Uint8Array {
  const binary = atob(data), bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
  return bytes;
}
/** The reply the CLI prints: one NDJSON line per record result, plus the counters it needs. */
export function wireString(reply: WireReply, engine?: Json): string {
  const { results, ...rest } = reply;
  return JSON.stringify({ ...rest, lines: results.map(r => JSON.stringify(r)), ...(engine !== undefined ? { engine } : {}) });
}
