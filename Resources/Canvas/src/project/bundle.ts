import { hashJson } from '../engine/hash.ts';
import { CanvasError } from '../engine/model.ts';
import type { Json } from '../engine/protocol.ts';
import { hashBytes } from '../host/storage.ts';
import type { ProjectReader } from './discover.ts';
// The exact bytes of a project build output, as provenance. The adapter runs only what is in this
// folder; the hashes pin it to the adapter selection so a checkpoint names what it was built against.
export const BUNDLE_LIMITS = { files: 150, depth: 8, bytes: 64 * 1024 * 1024 };
export type BundleFile = { path: string; sha256: string; bytes: number };
export async function hashBundle(reader: ProjectReader, buildDir: string): Promise<{ files: BundleFile[]; hash: string }> {
  const files: BundleFile[] = [];
  let total = 0;
  const walk = async (dir: string, depth: number) => {
    if (depth > BUNDLE_LIMITS.depth) throw new CanvasError('adapter_bundle', `the build output nests deeper than ${BUNDLE_LIMITS.depth} folders`);
    for (const entry of [...await reader.list(dir ? `${buildDir}/${dir}` : buildDir)].sort((a, b) => a.name < b.name ? -1 : 1)) {
      const rel = dir ? `${dir}/${entry.name}` : entry.name;
      if (entry.kind === 'symlink') throw new CanvasError('adapter_bundle', `${rel} is a symbolic link; the adapter never serves links`);
      if (entry.kind === 'directory') { await walk(rel, depth + 1); continue; }
      if (entry.kind !== 'file') continue;
      if (files.length >= BUNDLE_LIMITS.files) throw new CanvasError('adapter_bundle', `the build output has more than ${BUNDLE_LIMITS.files} files; bundle it`);
      const bytes = await reader.read(`${buildDir}/${rel}`);
      total += bytes.length;
      if (total > BUNDLE_LIMITS.bytes) throw new CanvasError('adapter_bundle', 'the build output exceeds 64 MiB');
      files.push({ path: rel, sha256: hashBytes(bytes), bytes: bytes.length });
    }
  };
  await walk('', 0);
  files.sort((a, b) => a.path < b.path ? -1 : 1);
  return { files, hash: hashJson(files as unknown as Json) };
}
