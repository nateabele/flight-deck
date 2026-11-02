import { hashJson } from '../engine/hash.ts';
import { CanvasError } from '../engine/model.ts';
import type { CanvasEngine } from '../engine/commit.ts';
import type { CanvasHost, Resource } from '../engine/protocol.ts';
import { hashBytes } from '../host/storage.ts';
import type { Manifest } from './manifest.ts';
// Selected project files become immutable, content-addressed resources of the canvas. The
// engine already pins resources into checkpoints and refuses to change a registered version,
// so retention for restore needs nothing new: a changed file is simply a new version.
export type ProjectSelection = { tokens?: string[]; components?: string[]; assets?: string[] };
export type ProjectResourceBundle = { resources: Resource[]; blobs: { hash: string; bytes: Uint8Array }[] };
export async function projectResources(manifest: Manifest, selection: ProjectSelection, read: (path: string) => Promise<Uint8Array>): Promise<ProjectResourceBundle> {
  const wanted: { resourceId: string; kind: Resource['kind']; path: string }[] = [];
  for (const path of selection.tokens ?? []) {
    if (!manifest.tokens.some(t => t.path === path)) throw new CanvasError('unknown_resource', `no discovered tokens in ${path}`);
    wanted.push({ resourceId: `project.tokens:${path}`, kind: 'tokens', path });
  }
  for (const name of selection.components ?? []) {
    const component = manifest.components.find(c => c.name === name);
    if (!component) throw new CanvasError('unknown_component', `no project component named ${name}`);
    wanted.push({ resourceId: `project.component:${name}`, kind: 'component', path: component.path });
  }
  for (const path of selection.assets ?? []) {
    const asset = manifest.assets.find(a => a.path === path);
    if (!asset) throw new CanvasError('unknown_resource', `no discovered asset ${path}`);
    wanted.push({ resourceId: `project.asset:${path}`, kind: asset.kind === 'font' ? 'font' : 'asset', path });
  }
  const resources: Resource[] = [], blobs: ProjectResourceBundle['blobs'] = [];
  for (const { resourceId, kind, path } of wanted) {
    const bytes = await read(path), blobHash = hashBytes(bytes), recorded = manifest.files.find(f => f.path === path)?.sha256;
    // The bytes registered are the bytes the manifest describes; a file edited since discovery is refused.
    if (recorded && recorded !== blobHash) throw new CanvasError('manifest_changed', `${path} changed since discovery; discover again`);
    const body = { resourceId, version: `sha256:${blobHash.slice(0, 16)}`, kind, dependencies: [], blobHash, byteLength: bytes.length };
    resources.push({ ...body, hash: hashJson(body) });
    blobs.push({ hash: blobHash, bytes });
  }
  resources.sort((a, b) => a.resourceId < b.resourceId ? -1 : 1);
  return { resources, blobs };
}
export async function registerProjectResources(engine: Pick<CanvasEngine, 'submitMetadata'>, host: Pick<CanvasHost, 'putBlob'>, canvasId: string, bundle: ProjectResourceBundle,
  options: { eventPrefix: string; scopeId: string; actorId: string }) {
  for (const blob of bundle.blobs) if (await host.putBlob(canvasId, blob.bytes) !== blob.hash) throw new CanvasError('hash', 'project blob write differs');
  for (const resource of bundle.resources) {
    const id = `${options.eventPrefix}:${resource.resourceId}@${resource.version}`;
    await engine.submitMetadata({ eventId: id, actorId: options.actorId, scopeId: options.scopeId, transactionId: id, kind: 'resource', payload: resource });
  }
}
/** The manifest itself, as an immutable blob, so provenance and hashes survive export and recovery. */
export function manifestResource(manifest: Manifest): { resource: Resource; blob: { hash: string; bytes: Uint8Array } } {
  const bytes = new TextEncoder().encode(JSON.stringify(manifest)), blobHash = hashBytes(bytes);
  const body = { resourceId: 'project.manifest', version: `sha256:${blobHash.slice(0, 16)}`, kind: 'asset' as const, dependencies: [], blobHash, byteLength: bytes.length };
  return { resource: { ...body, hash: hashJson(body) }, blob: { hash: blobHash, bytes } };
}
/** The build output the isolated adapter runs, as hashes of every file, so the selection pins exactly what it ran. */
export function bundleResource(bundle: { files: unknown[]; hash: string }): { resource: Resource; blob: { hash: string; bytes: Uint8Array } } {
  const bytes = new TextEncoder().encode(JSON.stringify(bundle.files)), blobHash = hashBytes(bytes);
  const body = { resourceId: 'project.bundle', version: `sha256:${bundle.hash.slice(0, 16)}`, kind: 'asset' as const, dependencies: [], blobHash, byteLength: bytes.length };
  return { resource: { ...body, hash: hashJson(body) }, blob: { hash: blobHash, bytes } };
}
