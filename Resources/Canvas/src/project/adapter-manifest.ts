import { z } from 'zod';
import { CanvasError } from '../engine/model.ts';
// `fd-adapter.json`, in the project's build output: what the isolated adapter is, what it can do and which
// network responses it may see. TypeScript interprets it; native code reads only `entry` and `fixtures`
// (to route them) and applies the same bounds.
const relative = z.string().min(1).max(256).refine(v => !v.startsWith('/') && !v.includes('\\') && v.split('/').every(part => part !== '' && part !== '.' && part !== '..'), 'a relative path without . or .. parts');
export const fixtureSchema = z.strictObject({
  path: z.string().min(1).max(256).refine(v => v.startsWith('/') && !/[?#]/.test(v) && relative.safeParse(v.slice(1)).success, 'an absolute URL path such as /api/orders'),
  status: z.number().int().min(100).max(599), contentType: z.string().max(100).regex(/^[A-Za-z0-9.+-]+\/[A-Za-z0-9.+-]+(;[ -~]*)?$/), file: relative });
export const adapterManifestSchema = z.strictObject({
  schemaVersion: z.literal(1), name: z.string().min(1).max(80), entry: relative.default('index.html'),
  fixtures: z.array(fixtureSchema).max(32).default([]).refine(list => new Set(list.map(f => f.path)).size === list.length, 'duplicate fixture path'),
  capabilities: z.strictObject({ stateCapture: z.boolean().default(false), perControlHistory: z.boolean().default(false) }).default({ stateCapture: false, perControlHistory: false }),
});
export type AdapterManifest = z.infer<typeof adapterManifestSchema>;
export function parseAdapterManifest(bytes: Uint8Array): AdapterManifest {
  if (bytes.length > 64 * 1024) throw new CanvasError('adapter_manifest', 'fd-adapter.json is at most 64 KiB');
  let value: unknown;
  try { value = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes)); } catch { throw new CanvasError('adapter_manifest', 'fd-adapter.json is not UTF-8 JSON'); }
  const parsed = adapterManifestSchema.safeParse(value);
  if (!parsed.success) throw new CanvasError('adapter_manifest', 'fd-adapter.json: ' + parsed.error.issues.slice(0, 2).map(i => `${i.path.join('.') || 'file'}: ${i.message}`).join('; '));
  return parsed.data;
}
