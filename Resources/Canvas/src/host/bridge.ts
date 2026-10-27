import { appendRequestSchema, commitAckSchema, recoveryBundleSchema, leaseSchema } from '../engine/protocol.ts';
import type { CanvasHost, EngineLease, AppendRequest } from '../engine/protocol.ts';
import { hashBytes } from './storage.ts';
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
            throw new Error('lease mismatch'); return recoveryBundleSchema.parse(await call('load', null)); },
        async append(input: AppendRequest) { const r = appendRequestSchema.parse(input); check(r.canvasId); if (r.lease.instanceId !== lease.instanceId || r.lease.generation !== lease.generation)
            throw new Error('lease mismatch'); return commitAckSchema.parse(await call('append', r)); },
        async putBlob(id, bytes) { check(id); if (bytes.length > 16 * 1024 * 1024)
            throw new Error('blob limit'); const hash = await call('putBlob', Array.from(bytes)); if (hash !== hashBytes(bytes))
            throw new Error('blob hash'); return hash as string; },
        async getBlob(id, hash) { check(id); if (!/^[0-9a-f]{64}$/.test(hash))
            throw new Error('blob hash'); const raw = await call('getBlob', hash); if (!Array.isArray(raw) || raw.length > 16 * 1024 * 1024 || !raw.every(v => Number.isInteger(v) && v >= 0 && v <= 255))
            throw new Error('blob bytes'); const bytes = Uint8Array.from(raw); if (hashBytes(bytes) !== hash)
            throw new Error('blob hash'); return bytes; },
        async deliveryStatus(id, messageId) { check(id); const status = await call('deliveryStatus', messageId); if (!['queued', 'delivered', 'acknowledged', 'failed'].includes(status as string))
            throw new Error('receipt'); return status as 'queued' | 'delivered' | 'acknowledged' | 'failed'; },
    };
}
