import { hashBytes } from '../host/storage.ts';
import { sealManifest } from './manifest.ts';
import type { Component, Manifest, ManifestBody, Token } from './manifest.ts';
import { frameworksFromPackage, parseCssTokens, parseJsonTokens, parseReactComponent, parseSvelteComponent, parseVueComponent } from './scan-web.ts';
import { parseAppKit, parseSwiftUI } from './scan-native.ts';
// Read-only discovery. TypeScript asks the host to list and read bounded files, and
// interprets the bytes. Discovery never executes project code, never runs a package
// manager and never installs dependencies: dynamic configuration (a Tailwind config, a
// theme module) is reported as not evaluated rather than run.
export type ProjectEntry = { name: string; kind: 'file' | 'directory' | 'symlink' | 'other'; size: number; modified: number };
export interface ProjectReader {
  list(path: string): Promise<ProjectEntry[]>;
  read(path: string): Promise<Uint8Array>;
}
export type DiscoverLimits = { maxReads: number; maxDepth: number; maxDirectories: number; maxTextBytes: number; maxHashedAssets: number };
export const defaultLimits: DiscoverLimits = { maxReads: 200, maxDepth: 8, maxDirectories: 200, maxTextBytes: 128 * 1024, maxHashedAssets: 24 };
export type DiscoverStats = { listed: number; read: number; bytesRead: number; reused: number };
const ignored = new Set(['node_modules', 'dist', 'build', 'out', '.next', '.nuxt', '.svelte-kit', '.turbo', 'coverage', 'vendor', 'Pods', 'Carthage', 'DerivedData', '.build', '.swiftpm', '.gradle', 'target', '__pycache__', 'venv', '.venv']);
const imageExt = new Set(['png', 'jpg', 'jpeg', 'gif', 'svg', 'webp', 'ico', 'pdf']), fontExt = new Set(['woff', 'woff2', 'ttf', 'otf']);
type Kind = 'package' | 'tokens' | 'css' | 'react' | 'vue' | 'svelte' | 'swift' | 'asset';
const order: Kind[] = ['package', 'tokens', 'css', 'react', 'vue', 'svelte', 'swift', 'asset'];
function classify(path: string): Kind | 'config' | null {
  const name = path.split('/').pop()!, ext = name.includes('.') ? name.split('.').pop()!.toLowerCase() : '';
  if (name === 'package.json' && path.split('/').length <= 3) return 'package';
  if (/^tailwind\.config\.[cm]?[jt]s$/.test(name) || /^theme\.[cm]?[jt]s$/.test(name)) return 'config';
  if (ext === 'json' && /(^|[.-])tokens?\.json$/i.test(name)) return 'tokens';
  if (ext === 'css') return 'css';
  if (ext === 'tsx' || ext === 'jsx') return 'react';
  if (ext === 'vue') return 'vue';
  if (ext === 'svelte') return 'svelte';
  if (ext === 'swift' && name !== 'Package.swift') return 'swift';
  if (imageExt.has(ext) || fontExt.has(ext)) return 'asset';
  return null;
}
const failure = (error: unknown) => { const code = (error as { code?: unknown })?.code; return typeof code === 'string' ? code : 'read_failed'; };
type Candidate = { path: string; entry: ProjectEntry; kind: Kind };
export async function discoverProject(reader: ProjectReader, options: { previous?: Manifest; limits?: Partial<DiscoverLimits> } = {}): Promise<{ manifest: Manifest; stats: DiscoverStats }> {
  const limits = { ...defaultLimits, ...options.limits };
  const stats: DiscoverStats = { listed: 0, read: 0, bytesRead: 0, reused: 0 };
  const diagnostics: ManifestBody['diagnostics'] = [];
  const note = (code: string, path: string | undefined, message: string) => diagnostics.push({ code, ...(path ? { path } : {}), message });
  let truncated = false;
  // Breadth first and sorted, so a budget cut falls the same way on every run.
  const candidates: Candidate[] = [];
  const queue: { path: string; depth: number }[] = [{ path: '', depth: 0 }];
  while (queue.length) {
    const { path, depth } = queue.shift()!;
    if (stats.listed >= limits.maxDirectories) { truncated = true; note('limit', path, `directory budget of ${limits.maxDirectories} spent`); break; }
    stats.listed++;
    let entries: ProjectEntry[];
    // An unreadable root means the host refused this canvas, not that the project is empty.
    try { entries = await reader.list(path); } catch (error) { if (path === '') throw error; note(failure(error), path, 'directory could not be listed'); continue; }
    for (const entry of [...entries].sort((a, b) => a.name < b.name ? -1 : 1)) {
      const full = path ? `${path}/${entry.name}` : entry.name;
      if (entry.kind === 'symlink') { note('symlink_skipped', full, 'symbolic links are never followed'); continue; }
      if (entry.kind === 'directory') {
        if (ignored.has(entry.name)) note('ignored', full, 'dependency or build output is not discovered');
        else if (depth + 1 > limits.maxDepth) note('limit', full, `depth limit ${limits.maxDepth}`);
        else queue.push({ path: full, depth: depth + 1 });
        continue;
      }
      if (entry.kind !== 'file') continue;
      const kind = classify(full);
      if (kind === 'config') note('not_executed', full, 'dynamic configuration is not evaluated: discovery never executes project code');
      else if (kind) candidates.push({ path: full, entry, kind });
    }
  }
  candidates.sort((a, b) => order.indexOf(a.kind) - order.indexOf(b.kind) || (a.path < b.path ? -1 : 1));
  const previous = new Map((options.previous?.files ?? []).map(f => [f.path, f]));
  const files: ManifestBody['files'] = [], tokens: Token[] = [], components: Component[] = [], assets: ManifestBody['assets'] = [];
  const frameworks = new Set<string>(), native = new Set<string>();
  let hashed = 0;
  for (const { path, entry, kind } of candidates) {
    const before = previous.get(path);
    if (before && before.bytes === entry.size && before.modified === entry.modified) {
      // Unchanged since the previous manifest: reuse what was read from it, with no read.
      stats.reused++; files.push({ ...before }); before.detected?.forEach(f => frameworks.add(f));
      tokens.push(...(options.previous?.tokens ?? []).filter(t => t.path === path));
      for (const c of options.previous?.components ?? []) if (c.path === path) { components.push(structuredClone(c)); (c.framework === 'swiftui' || c.framework === 'appkit' ? native : frameworks).add(c.framework); }
      for (const a of options.previous?.assets ?? []) if (a.path === path) assets.push({ ...a });
      if (kind === 'asset' && before.sha256) hashed++;
      continue;
    }
    if (kind === 'asset') {
      const ext = path.split('.').pop()!.toLowerCase();
      const asset = { path, kind: fontExt.has(ext) ? 'font' as const : 'image' as const, bytes: entry.size, sha256: null as string | null };
      if (hashed < limits.maxHashedAssets && entry.size <= limits.maxTextBytes * 8) {
        if (stats.read >= limits.maxReads) { truncated = true; note('limit', path, `read budget of ${limits.maxReads} spent`); assets.push(asset); continue; }
        try { const bytes = await reader.read(path); stats.read++; stats.bytesRead += bytes.length; asset.sha256 = hashBytes(bytes); asset.bytes = bytes.length; hashed++; files.push({ path, sha256: asset.sha256, bytes: bytes.length, modified: entry.modified }); }
        catch (error) { note(failure(error), path, 'asset could not be hashed'); }
      } else files.push({ path, sha256: null, bytes: entry.size, modified: entry.modified });
      assets.push(asset); continue;
    }
    if (entry.size > limits.maxTextBytes) { note('project_too_large', path, `file exceeds the ${limits.maxTextBytes} byte scan limit`); continue; }
    if (stats.read >= limits.maxReads) { truncated = true; note('limit', path, `read budget of ${limits.maxReads} spent`); continue; }
    let bytes: Uint8Array;
    try { bytes = await reader.read(path); } catch (error) { note(failure(error), path, 'file could not be read'); continue; }
    stats.read++; stats.bytesRead += bytes.length;
    let text: string;
    try { text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); } catch { note('invalid_utf8', path, 'file is not UTF-8 text'); continue; }
    const file: ManifestBody['files'][number] = { path, sha256: hashBytes(bytes), bytes: bytes.length, modified: entry.modified };
    files.push(file);
    try {
      if (kind === 'package') { file.detected = frameworksFromPackage(text); file.detected.forEach(f => frameworks.add(f)); }
      else if (kind === 'css') tokens.push(...parseCssTokens(text, path));
      else if (kind === 'tokens') tokens.push(...parseJsonTokens(text, path));
      else if (kind === 'react' || kind === 'vue' || kind === 'svelte') {
        const found = kind === 'react' ? parseReactComponent(text, path) : kind === 'vue' ? parseVueComponent(text, path) : parseSvelteComponent(text, path);
        if (found) { components.push({ ...found, path, framework: kind }); frameworks.add(kind); }
      } else if (kind === 'swift') {
        for (const view of parseSwiftUI(text)) { components.push({ name: view.name, path, framework: 'swiftui', props: view.props, recipe: view.recipe }); native.add('swiftui'); }
        for (const view of parseAppKit(text)) { components.push({ name: view.name, path, framework: 'appkit', props: [], recipe: view.recipe }); native.add('appkit'); }
      }
    } catch { note('parse_failed', path, 'file content could not be interpreted'); }
  }
  const web = frameworks.size > 0 || tokens.length > 0 || assets.length > 0 && native.size === 0, nat = native.size > 0;
  const body: ManifestBody = { schemaVersion: 1, platform: web && nat ? 'mixed' : nat ? 'native' : web ? 'web' : 'unknown',
    frameworks: [...frameworks, ...native], files, tokens, components, assets, diagnostics, truncated };
  return { manifest: sealManifest(body), stats };
}
