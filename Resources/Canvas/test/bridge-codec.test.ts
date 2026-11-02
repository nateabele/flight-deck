import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createCanvasHost } from '../src/host/bridge.ts';
import { hashBytes } from '../src/host/storage.ts';
test('blob codec is bounded base64, lossless at 16MiB, and verifies hashes', async () => {
  const bytes = new Uint8Array(16 * 1024 * 1024).fill(255);
  const hash = hashBytes(bytes);
  const host = createCanvasHost('canvas', { instanceId: 'instance', generation: 'generation' }, async m => {
    if (m.method === 'putBlob') {
      const p = m.payload as { encoding: string; data: string };
      assert.equal(p.encoding, 'base64');
      assert.ok(p.data.length < 23 * 1024 * 1024);
      assert.deepEqual(new Uint8Array(Buffer.from(p.data, 'base64')), bytes);
      return hash;
    }
    return { encoding: 'base64', data: Buffer.from(bytes).toString('base64') };
  });
  assert.equal(await host.putBlob('canvas', bytes), hash);
  assert.deepEqual(await host.getBlob('canvas', hash), bytes);
  await assert.rejects(host.putBlob('canvas', new Uint8Array(bytes.length + 1)), /limit/);
  const corrupt = createCanvasHost('canvas', { instanceId: 'i', generation: 'g' }, async () => ({ encoding: 'base64', data: 'YQ==' }));
  await assert.rejects(corrupt.getBlob('canvas', hash), /hash/);
});
