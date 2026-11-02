import { snapshotRefSchema, appendRequestSchema, commitAckSchema, recoveryBundleSchema, leaseSchema, deliveryStatusSchema, storedEventSchema, RECOVERY_PAGE_EVENTS } from '../engine/protocol.ts';
import type { CanvasHost, EngineLease, AppendRequest } from '../engine/protocol.ts';
import { hashBytes } from './storage.ts';
import { z } from 'zod';
import type { ProjectReader } from '../project/discover.ts';
export type NativeTransport = (message: {
    transportVersion: 1;
    canvasId: string;
    lease: EngineLease;
    method: string;
    payload: unknown;
}) => Promise<unknown>;
// The coordinator supplies this transport only to its trusted shell. Producer IDs never select authority.
export function createCanvasHost(canvasId: string, leaseInput: EngineLease, transport: NativeTransport): CanvasHost {
    const lease = leaseSchema.parse(leaseInput);
    const call = (method: string, payload: unknown) => transport({ transportVersion: 1, canvasId, lease: { ...lease }, method, payload });
    const check = (id: string) => { if (id !== canvasId)
        throw new Error('canvas authority mismatch'); };
    return {
        async load(id, supplied) { check(id); if (supplied.instanceId !== lease.instanceId || supplied.generation !== lease.generation)
            throw new Error('lease mismatch'); return recoveryBundleSchema.parse(await call('load', { header: true })); },
        async readEvents(id, after, limit) { check(id); if (!Number.isSafeInteger(after) || after < 0 || !Number.isSafeInteger(limit) || limit < 1 || limit > RECOVERY_PAGE_EVENTS)
            throw new Error('event page'); return z.array(storedEventSchema).max(limit).parse(((await call('events', { after, limit })) as { events?: unknown })?.events); },
        async progress(id, seq) { check(id); await call('recoveryProgress', seq); },
        async append(input: AppendRequest) { const r = appendRequestSchema.parse(input); check(r.canvasId); if (r.lease.instanceId !== lease.instanceId || r.lease.generation !== lease.generation)
            throw new Error('lease mismatch'); return commitAckSchema.parse(await call('append', r)); },
        async recordSnapshot(id, input) { check(id); const ref = snapshotRefSchema.parse(input.ref); if (!Number.isSafeInteger(input.throughSeq) || input.throughSeq < 1) throw new Error('snapshot sequence');
            await call('recordSnapshot', { throughSeq: input.throughSeq, ref }); },
        async putBlob(id, bytes) { check(id); if (bytes.length > 16 * 1024 * 1024)
            throw new Error('blob limit'); const hash = await call('putBlob', { encoding: 'base64', data: encodeBytes(bytes) }); if (hash !== hashBytes(bytes))
            throw new Error('blob hash'); return hash as string; },
        async getBlob(id, hash) { check(id); if (!/^[0-9a-f]{64}$/.test(hash))
            throw new Error('blob hash'); const raw = await call('getBlob', hash); const bytes = decodeBytes(raw); if (hashBytes(bytes) !== hash)
            throw new Error('blob hash'); return bytes; },
        async deliveryStatus(id, messageId) { check(id); return deliveryStatusSchema.parse(await call('deliveryStatus', messageId)); },
    };
}

// Avoid sixteen million boxed numbers and their ~60MiB JSON representation.
export function encodeBytes(bytes: Uint8Array): string {
    const pieces: string[] = [];
    for (let i = 0; i < bytes.length; i += 32768) pieces.push(String.fromCharCode(...bytes.subarray(i, i + 32768)));
    return btoa(pieces.join(''));
}
export function decodeBytes(raw: unknown): Uint8Array {
    const value = raw as { encoding?: string; data?: string } | null;
    if (!value || value.encoding !== 'base64' || typeof value.data !== 'string' || value.data.length > 22369624 ||
        value.data.length % 4 !== 0 || /[^A-Za-z0-9+/=]/.test(value.data)) throw new Error('blob bytes');
    const binary = atob(value.data);
    if (binary.length > 16 * 1024 * 1024) throw new Error('blob limit');
    return Uint8Array.from(binary, c => c.charCodeAt(0));
}

// Read-only project access for discovery. Native bounds and authorizes each call (project root
// confinement, no symlink following, size and count caps); TypeScript interprets the bytes.
const projectEntrySchema = z.strictObject({ name: z.string().min(1).max(255), kind: z.enum(['file', 'directory', 'symlink', 'other']), size: z.number().int().nonnegative(), modified: z.number().int().nonnegative() });
export function createProjectReader(canvasId: string, leaseInput: EngineLease, transport: NativeTransport): ProjectReader {
    const lease = leaseSchema.parse(leaseInput);
    const call = (method: string, payload: string) => transport({ transportVersion: 1, canvasId, lease: { ...lease }, method, payload });
    return {
        async list(path) { return z.array(projectEntrySchema).max(1000).parse(((await call('projectList', path)) as { entries?: unknown })?.entries); },
        async read(path) { return decodeBytes(await call('projectRead', path)); },
    };
}
