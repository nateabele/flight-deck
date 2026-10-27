import { sha256 } from '@noble/hashes/sha2.js';
import { bytesToHex } from '@noble/hashes/utils.js';
import { hashJson } from '../engine/hash.ts';
import { resourceSchema } from '../engine/protocol.ts';
import type { Resource, Json } from '../engine/protocol.ts';
import { KIT_VERSION, RENDERER_VERSION, PROFILE_IDS, canonicalType, catalog } from './catalog.ts';
export const bundledResourceDefinitions: ReadonlyArray<{ file: string; resourceId: string; version: string; kind: Resource['kind']; }> = [
  { file: 'kit.css', resourceId: 'builtin.kit.css', version: KIT_VERSION, kind: 'kit' },
  { file: 'kit-catalog.json', resourceId: 'builtin.kit.catalog', version: KIT_VERSION, kind: 'component' },
  ...PROFILE_IDS.map(id => ({ file: `${id}.json`, resourceId: `builtin.profile.${id}`, version: id, kind: 'tokens' as const })),
  { file: 'preview.js', resourceId: 'builtin.renderer', version: RENDERER_VERSION, kind: 'provider' },
  { file: 'shell.js', resourceId: 'builtin.engine', version: 'canvas-engine-1+checkpoints-1.0.4', kind: 'engine' },
  { file: 'NOTICES.txt', resourceId: 'builtin.notices', version: KIT_VERSION, kind: 'asset' },
];
export type PinnedResource = { resource: Resource; file: string; blobHash: string; byteLength: number; };
export type KitManifest = { schemaVersion: 1; kitVersion: string; rendererVersion: string; profiles: Record<string, string>; resources: PinnedResource[]; };
export function resourceDependencyHash(pin: Omit<PinnedResource, 'resource'> & { resource: Omit<Resource, 'hash'>; }): string {
  return hashJson({ resource: pin.resource, file: pin.file, blobHash: pin.blobHash, byteLength: pin.byteLength } as Json);
}
export function validateKitManifest(input: unknown, mode: 'current' | 'retained' = 'current'): KitManifest {
  const m = input as KitManifest;
  if (!m || m.schemaVersion !== 1 || !/^apple-kit-\d+\.\d+\.\d+$/.test(m.kitVersion) || !/^canvas-renderer-\d+\.\d+\.\d+$/.test(m.rendererVersion) || !Array.isArray(m.resources) || m.resources.length !== 7 || !m.profiles || Object.keys(m.profiles).length !== 2) throw new Error('missing_kit_version: read-only until exact kit resources are available');
  if (mode === 'current' && (m.kitVersion !== KIT_VERSION || m.rendererVersion !== RENDERER_VERSION || Object.keys(m.profiles).sort().join() !== [...PROFILE_IDS].sort().join())) throw new Error('missing_kit_version: read-only until exact kit resources are available');
  const ids = new Set<string>(), files = new Set<string>();
  for (const pin of m.resources) {
    const resource = resourceSchema.parse(pin.resource);
    const definition = bundledResourceDefinitions.find(d => d.file === pin.file);
    if (mode === 'current' && (!definition || resource.resourceId !== definition.resourceId || resource.version !== definition.version || resource.kind !== definition.kind)) throw new Error('invalid_kit_manifest: substituted resource');
    if (mode === 'retained') {
      const expected = pin.file.startsWith('macOS-') && Object.hasOwn(m.profiles, pin.file.slice(0, -5))
        ? { resourceId: m.profiles[pin.file.slice(0, -5)], kind: 'tokens', version: pin.file.slice(0, -5) }
        : ({ 'kit.css': { resourceId: 'builtin.kit.css', kind: 'kit', version: m.kitVersion },
          'kit-catalog.json': { resourceId: 'builtin.kit.catalog', kind: 'component', version: m.kitVersion },
          'preview.js': { resourceId: 'builtin.renderer', kind: 'provider', version: m.rendererVersion },
          'shell.js': { resourceId: 'builtin.engine', kind: 'engine', version: resource.version },
          'NOTICES.txt': { resourceId: 'builtin.notices', kind: 'asset', version: m.kitVersion } } as Record<string, { resourceId: string; kind: string; version: string }>)[pin.file];
      if (!expected || resource.resourceId !== expected.resourceId || resource.kind !== expected.kind || resource.version !== expected.version) throw new Error('invalid_kit_manifest: substituted retained resource');
    }
    if (!/^[\w.-]+$/.test(pin.file) || !/^[a-f0-9]{64}$/.test(pin.blobHash) || !Number.isSafeInteger(pin.byteLength) || pin.byteLength < 0 || ids.has(resource.resourceId) || files.has(pin.file)) throw new Error('invalid_kit_manifest');
    const { hash, ...metadata } = resource;
    if (hash !== resourceDependencyHash({ ...pin, resource: metadata })) throw new Error('kit_dependency_hash_mismatch');
    ids.add(resource.resourceId); files.add(pin.file);
  }
  for (const pin of m.resources) for (const ref of pin.resource.dependencies) {
    if (!m.resources.some(other => other.resource.resourceId === ref.resourceId && other.resource.version === ref.version && other.resource.hash === ref.hash)) throw new Error('missing_kit_dependency');
  }
  for (const profile of Object.keys(m.profiles)) if (!/^macOS-(15|26)(-v\d+)?$/.test(profile) || m.profiles[profile] !== `builtin.profile.${profile}` || !ids.has(m.profiles[profile])) throw new Error('missing_kit_profile');
  return structuredClone(m);
}
// Task5 calls putBlob(bytes) on these exact bytes. Resource.hash is an FD-C14N-1
// dependency fingerprint; blobHash is SHA256(raw bytes), as native storage expects.
export async function captureKitResources(input: unknown, read: (file: string) => Promise<Uint8Array>) {
  const manifest = validateKitManifest(input);
  const blobs: { pin: PinnedResource; bytes: Uint8Array; }[] = [];
  for (const pin of manifest.resources) {
    const bytes = new Uint8Array(await read(pin.file));
    if (bytes.length !== pin.byteLength || bytesToHex(sha256(bytes)) !== pin.blobHash) throw new Error(`missing_kit_bytes: ${pin.file}`);
    blobs.push({ pin, bytes });
  }
  return { manifest, dependencyHash: hashJson(manifest as unknown as Json), blobs };
}

export type ResourceReference = Pick<Resource, 'resourceId' | 'version' | 'hash'>;
export function reference(resource: Resource): ResourceReference { return { resourceId: resource.resourceId, version: resource.version, hash: resource.hash }; }
export function kitDependencyReferences(input: unknown, profileId: string): ResourceReference[] {
  const manifest = validateKitManifest(input);
  if (!Object.hasOwn(manifest.profiles, profileId)) throw new Error('missing_kit_profile');
  return manifest.resources.filter(pin => !pin.resource.resourceId.startsWith('builtin.profile.') || pin.resource.resourceId === manifest.profiles[profileId]).map(pin => reference(pin.resource));
}
export function componentResource(input: unknown, type: string): Resource {
  const manifest = validateKitManifest(input), canonical = canonicalType(type);
  if (!Object.hasOwn(catalog, canonical)) throw new Error(`unsupported_component: ${type}`);
  const catalogRef = reference(manifest.resources.find(p => p.resource.resourceId === 'builtin.kit.catalog')!.resource);
  const body = { type: canonical, recipe: catalog[canonical], catalog: catalogRef };
  return { resourceId: `builtin.component.${canonical}`, version: KIT_VERSION, kind: 'component', hash: hashJson(body as unknown as Json), dependencies: [catalogRef] };
}

import { decodeBytes } from '../host/bridge.ts';
import type { NativeTransport } from '../host/bridge.ts';
import type { EngineLease } from '../engine/protocol.ts';
const fixedFiles = new Set(['kit-manifest.json', 'kit.css', 'kit-catalog.json', ...PROFILE_IDS.map(id => `${id}.json`), 'preview.js', 'shell.js', 'NOTICES.txt']);
export function createBundledKitReader(canvasId: string, lease: EngineLease, transport: NativeTransport) {
  const boundLease = { ...lease };
  return async (file: string): Promise<Uint8Array> => {
    if (!fixedFiles.has(file)) throw new Error('unsupported_kit_resource');
    return decodeBytes(await transport({ transportVersion: 1, canvasId, lease: { ...boundLease }, method: 'bundledResource', payload: file }));
  };
}
