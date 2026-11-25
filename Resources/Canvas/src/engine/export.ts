import type { DocumentState, Json } from './protocol.ts';
import { fail } from './model.ts';
import { loadCheckpoint, jsonBytes } from './checkpoints.ts';
import type { HydratedCheckpoint } from './checkpoints.ts';
import { declarationOf } from './screens.ts';
import type { Screen, Viewport } from './screens.ts';
import { validateKitManifest, bundledResourceDefinitions } from '../kit/resources.ts';
import { KIT_VERSION, RENDERER_VERSION, catalogMetadata } from '../kit/catalog.ts';
import { profiles } from '../kit/profiles.ts';
import { createRenderPlan } from '../renderer/plan.ts';
import { renderStaticPage } from '../renderer/static.ts';
import { hashBytes } from '../host/storage.ts';
import { PLAYER_FILES, PLAYER_FORMAT, playerDocument } from '../player/document.ts';
import { renderPlayerHtml } from '../player/html.ts';
// Export of ONE checkpoint: static, script-less pages (one per screen x viewport) beside the exact kit bytes the
// checkpoint pinned. Nothing here reads the live document, so later edits cannot change it, and nothing falls back
// to the bundled kit: a checkpoint whose pinned kit this build cannot draw (or whose bytes are gone) is refused with
// `version_missing`. Swift only writes the files this plan names, confined to the folder the user chose.
export const EXPORT_FORMAT = 'flightdeck-checkpoint-export';
export const STATIC_STYLESHEET = 'assets/kit.css';
export const MAX_PAGES = 256, MAX_HTML_BYTES = 8 * 1024 * 1024, MAX_ASSET_BYTES = 32 * 1024 * 1024;
// An export that carries the player is meant to be opened from a phone's cache, so it is held to a smaller whole: every file and every byte.
export const MAX_PLAYER_EXPORT_FILES = 64, MAX_PLAYER_EXPORT_BYTES = 10 * 1024 * 1024;
/** The player script, already built. The shell embeds it; nothing here builds or fetches code. */
export type PlayerBundle = { js: string };
// The scripts are the engine and the live renderer; a static page needs neither, so neither is exported.
const SHIPPED = new Set(['kit.css', 'kit-catalog.json', 'NOTICES.txt']);
const IMPLICIT_SCREEN: Screen = { id: 'root', label: 'Document' };
const IMPLICIT_VIEWPORT: Viewport = { id: 'default', profile: 'default', width: 1000, height: 720 };
export type CheckpointExport = {
  checkpointId: string; treeHash: string; entry: string; pages: Record<string, string>;
  html: { path: string; html: string }[]; assets: { path: string; blobHash: string; byteLength: number }[]; checkpointJson: string;
  /** Only with `options.player`: the player's entry file, one of the `html` files. */
  player?: string;
};
const stable = (value: unknown) => new TextDecoder().decode(jsonBytes(value)) + '\n';
export async function buildCheckpointExport(source: HydratedCheckpoint, read: (hash: string) => Promise<Uint8Array>, canvasId: string, options: { player?: PlayerBundle } = {}): Promise<CheckpointExport> {
  const missing = (why: string) => fail('version_missing', `${why}; this checkpoint cannot be exported until its pinned resources are available (the current kit is never substituted)`);
  const record = source.checkpoint;
  let checkpoint: HydratedCheckpoint;
  try { checkpoint = await loadCheckpoint(record, read); } catch (error) { return missing(`retained checkpoint bytes are missing or differ: ${String(error)}`); }
  if (!checkpoint.dependencies.kit) return missing('the checkpoint pinned no kit');
  let manifest;
  try { manifest = validateKitManifest(checkpoint.dependencies.kit, 'retained'); } catch (error) { return missing(`the pinned kit manifest is unusable: ${String(error)}`); }
  if (manifest.kitVersion !== KIT_VERSION) return missing(`the checkpoint pinned ${manifest.kitVersion}, but this build draws ${KIT_VERSION}`);
  // The markup and every inline metric come from THIS build's render plan, catalog and profiles. They are the pinned ones only if
  // the checkpoint pinned exactly them, so anything else is refused here, before a byte is drawn; nothing is substituted.
  if (manifest.rendererVersion !== RENDERER_VERSION) return missing(`the checkpoint pinned ${manifest.rendererVersion}, but this build draws with ${RENDERER_VERSION}`);
  const pinned = (file: string) => manifest.resources.find(p => p.file === file)!;
  const current = (value: unknown) => hashBytes(new TextEncoder().encode(JSON.stringify(value, null, 2) + '\n'));
  if (pinned('kit-catalog.json').blobHash !== current(catalogMetadata())) return missing('the pinned kit catalog is not the catalog this build draws with');
  for (const id of Object.keys(manifest.profiles)) {
    if (!Object.hasOwn(profiles, id) || pinned(`${id}.json`).blobHash !== current({ profile: id, metrics: profiles[id as keyof typeof profiles] })) return missing(`the pinned profile ${id} is not the metrics this build draws with`);
  }
  const assets: CheckpointExport['assets'] = [], files: Record<string, string> = {};
  let assetBytes = 0;
  const take = async (path: string, blobHash: string, byteLength: number) => {
    const bytes = await read(blobHash).catch(() => null);
    if (!bytes || bytes.length !== byteLength || hashBytes(bytes) !== blobHash) return missing(`pinned bytes for ${path} are missing or differ`);
    assetBytes += byteLength;
    if (assetBytes > MAX_ASSET_BYTES) fail('export_too_large', `pinned assets exceed ${MAX_ASSET_BYTES} bytes`);
    assets.push({ path: `assets/${path}`, blobHash, byteLength }); files[`assets/${path}`] = blobHash;
  };
  for (const pin of manifest.resources) if (SHIPPED.has(pin.file) || Object.hasOwn(manifest.profiles, pin.file.replace(/\.json$/, ''))) await take(pin.file, pin.blobHash, pin.byteLength);
  for (const resource of checkpoint.dependencies.resources) if (resource.blobHash) await take(`blobs/${resource.blobHash}`, resource.blobHash, resource.byteLength!);
  const scopeId = record.scopeId, nodes = checkpoint.nodes;
  const state: DocumentState = { documentId: record.documentId, revision: record.revision, branchId: record.branchId, rootId: scopeId, nodes, tombstones: [] };
  const declared = declarationOf(nodes[scopeId], nodes);
  const implicitScreens = declared.screens.length === 0, implicitViewports = declared.viewports.length === 0;
  const screens = implicitScreens ? [IMPLICIT_SCREEN] : declared.screens, viewports = implicitViewports ? [IMPLICIT_VIEWPORT] : declared.viewports;
  const defaultScreen = implicitScreens ? IMPLICIT_SCREEN.id : declared.defaultScreen!, defaultViewport = implicitViewports ? IMPLICIT_VIEWPORT.id : declared.defaultViewport!;
  if (screens.length * viewports.length > MAX_PAGES) fail('export_too_large', `more than ${MAX_PAGES} pages`);
  let plan;
  try { plan = createRenderPlan(state); } catch (error) { return fail('render_refused', `this checkpoint cannot be drawn statically: ${String(error)}`); }
  const html: CheckpointExport['html'] = [], pages: Record<string, string> = {};
  let htmlBytes = 0;
  for (const screen of screens) for (const viewport of viewports) {
    const path = `${screen.id}@${viewport.id}.html`;
    const page = renderStaticPage(state, { screenId: implicitScreens ? scopeId : screen.id, viewport, title: `${screen.label} (${viewport.id})`, stylesheet: STATIC_STYLESHEET }, plan);
    const bytes = new TextEncoder().encode(page);
    htmlBytes += bytes.length;
    if (htmlBytes > MAX_HTML_BYTES) fail('export_too_large', `pages exceed ${MAX_HTML_BYTES} bytes`);
    html.push({ path, html: page }); pages[`${screen.id}@${viewport.id}`] = path; files[path] = hashBytes(bytes);
  }
  const engine = bundledResourceDefinitions.find(d => d.resourceId === 'builtin.engine')!.version;
  let player: Record<string, string> | undefined;
  if (options.player) {
    const document = playerDocument({ checkpointId: record.id, treeHash: record.treeHash, engineVersion: manifest.resources.find(p => p.file === 'shell.js')!.resource.version, rendererVersion: manifest.rendererVersion,
      state, viewports, defaultViewport, interaction: checkpoint.interaction, stylesheet: STATIC_STYLESHEET });
    const documentJson = stable(document as unknown as Json), pageWidth = document.viewports[0].width;
    const playerHtml = renderPlayerHtml(documentJson, { title: record.label || record.id, stylesheet: STATIC_STYLESHEET, width: pageWidth });
    const extra = [[PLAYER_FILES.entry, playerHtml], [PLAYER_FILES.index, playerHtml], [PLAYER_FILES.script, options.player.js], [PLAYER_FILES.document, documentJson]];
    for (const [path, body] of extra) { html.push({ path, html: body }); files[path] = hashBytes(new TextEncoder().encode(body)); }
    player = { entry: PLAYER_FILES.entry, index: PLAYER_FILES.index, script: PLAYER_FILES.script, document: PLAYER_FILES.document, format: PLAYER_FORMAT };
  }
  const notices = assets.find(a => a.path === 'assets/NOTICES.txt')!;
  const entry = `${defaultScreen}@${defaultViewport}.html`;
  const checkpointJson = stable({
    format: EXPORT_FORMAT, formatVersion: 1, canvasId, checkpointId: record.id, label: record.label, documentId: record.documentId, scopeId, revision: record.revision, branchId: record.branchId,
    document: { rootId: scopeId, nodes }, manifest,
    hashes: { treeHash: record.treeHash, dependencyHash: record.dependencyHash, files },
    versions: { kit: manifest.kitVersion, renderer: manifest.rendererVersion, profiles: Object.keys(manifest.profiles).sort(), exporter: engine,
      engine: manifest.resources.find(p => p.file === 'shell.js')!.resource.version },
    licenses: [{ file: notices.path, sha256: notices.blobHash }],
    screens, viewports, defaultScreen, defaultViewport, implicit: implicitScreens || implicitViewports, pages, entry, ...(player ? { player } : {}),
  } as unknown as Json);
  if (player) {
    const bytes = html.reduce((sum, page) => sum + new TextEncoder().encode(page.html).length, 0) + assets.reduce((sum, asset) => sum + asset.byteLength, 0) + new TextEncoder().encode(checkpointJson).length;
    if (html.length + assets.length + 1 > MAX_PLAYER_EXPORT_FILES) fail('export_too_large', `a player export holds at most ${MAX_PLAYER_EXPORT_FILES} files (${html.length + assets.length + 1} here); declare fewer screens or viewports`);
    if (bytes > MAX_PLAYER_EXPORT_BYTES) fail('export_too_large', `a player export holds at most ${MAX_PLAYER_EXPORT_BYTES} bytes (${bytes} here)`);
  }
  return { checkpointId: record.id, treeHash: record.treeHash, entry: player ? PLAYER_FILES.index : entry, pages, html, assets, checkpointJson, ...(player ? { player: PLAYER_FILES.entry } : {}) };
}
