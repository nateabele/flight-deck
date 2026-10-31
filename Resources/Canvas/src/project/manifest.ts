import { z } from 'zod';
import { hashJson } from '../engine/hash.ts';
import { CanvasError } from '../engine/model.ts';
import type { Json } from '../engine/protocol.ts';
import { canonicalType, catalog } from '../kit/catalog.ts';
import type { CompactNode } from '../stream/compact.ts';
// The project manifest is TypeScript's interpretation of read-only file bytes: tokens,
// components, assets, provenance and hashes. Native code never sees any of it.
const hash = z.string().regex(/^[0-9a-f]{64}$/);
const path = z.string().min(1).max(1024);
export type RecipeNode = { type: string; ref?: string; props?: Record<string, string | boolean>; kids?: RecipeNode[] };
export const recipeSchema: z.ZodType<RecipeNode> = z.lazy(() => z.strictObject({ type: z.string().min(1).max(64), ref: z.string().max(128).optional(),
  props: z.record(z.string().max(64), z.union([z.string().max(256), z.boolean()])).optional(), kids: z.array(recipeSchema).max(64).optional() }));
export const tokenSchema = z.strictObject({ name: z.string().min(1).max(256), value: z.string().max(512), kind: z.enum(['color', 'dimension', 'font', 'shadow', 'other']), path, scope: z.string().max(80).optional() });
export const propSchema = z.strictObject({ name: z.string().min(1).max(128), type: z.string().max(200), optional: z.boolean() });
export const componentSchema = z.strictObject({ name: z.string().min(1).max(128), path, framework: z.enum(['react', 'vue', 'svelte', 'swiftui', 'appkit']), props: z.array(propSchema).max(64), recipe: recipeSchema.optional() });
export const assetSchema = z.strictObject({ path, kind: z.enum(['image', 'font', 'other']), bytes: z.number().int().nonnegative(), sha256: hash.nullable() });
// `detected` keeps what a package manifest contributed, so an unchanged one is not re-read.
export const fileSchema = z.strictObject({ path, sha256: hash.nullable(), bytes: z.number().int().nonnegative(), modified: z.number().int().nonnegative(), detected: z.array(z.string().max(32)).max(16).optional() });
export const diagnosticSchema = z.strictObject({ code: z.string().max(64), path: path.optional(), message: z.string().max(300) });
const body = { schemaVersion: z.literal(1), platform: z.enum(['web', 'native', 'mixed', 'unknown']), frameworks: z.array(z.string().max(32)).max(16),
  files: z.array(fileSchema), tokens: z.array(tokenSchema), components: z.array(componentSchema), assets: z.array(assetSchema), diagnostics: z.array(diagnosticSchema), truncated: z.boolean() };
export const manifestSchema = z.strictObject({ ...body, hash });
export type Manifest = z.infer<typeof manifestSchema>;
export type ManifestBody = Omit<Manifest, 'hash'>;
export type Token = z.infer<typeof tokenSchema>;
export type Component = z.infer<typeof componentSchema>;
export function sealManifest(input: ManifestBody): Manifest {
  // JSON arrays carry the order; sort once so equal projects hash equally.
  const sorted: ManifestBody = { ...input, frameworks: [...input.frameworks].sort(),
    files: [...input.files].sort((a, b) => a.path < b.path ? -1 : 1),
    tokens: [...input.tokens].sort((a, b) => a.path === b.path ? (a.name === b.name ? (a.scope ?? '') < (b.scope ?? '') ? -1 : 1 : a.name < b.name ? -1 : 1) : a.path < b.path ? -1 : 1),
    components: [...input.components].sort((a, b) => a.name === b.name ? (a.path < b.path ? -1 : 1) : a.name < b.name ? -1 : 1),
    assets: [...input.assets].sort((a, b) => a.path < b.path ? -1 : 1),
    diagnostics: [...input.diagnostics].sort((a, b) => (a.code + (a.path ?? '')) < (b.code + (b.path ?? '')) ? -1 : 1) };
  return manifestSchema.parse({ ...sorted, hash: hashJson(sorted as unknown as Json) });
}
export function verifyManifest(input: unknown): Manifest {
  const manifest = manifestSchema.parse(input), { hash: claimed, ...rest } = manifest;
  if (claimed !== hashJson(rest as unknown as Json)) throw new CanvasError('manifest_hash', 'manifest hash does not match its contents');
  return manifest;
}
/**
 * The view an agent keeps in context: names and counts, not interfaces. Full interfaces and
 * token lists are fetched on demand with `queryComponent` and `queryTokens`.
 */
export function compactManifest(m: Manifest, options: { maxTokens?: number; maxComponents?: number } = {}): string {
  const maxTokens = options.maxTokens ?? 24, maxComponents = options.maxComponents ?? 60;
  const more = (total: number, shown: number, what: string) => total > shown ? ` +${total - shown} more (query ${what})` : '';
  const lines = [`project ${m.platform} ${m.frameworks.join('+') || '-'} hash ${m.hash.slice(0, 16)} · ${m.components.length} components · ${m.tokens.length} tokens · ${m.assets.length} assets${m.truncated ? ' · truncated' : ''}`];
  if (m.components.length) lines.push('components: ' + m.components.slice(0, maxComponents).map(c => c.name).join(', ') + more(m.components.length, maxComponents, 'component NAME'));
  if (m.tokens.length) lines.push('tokens: ' + m.tokens.slice(0, maxTokens).map(t => `${t.name}${t.scope ? `[${t.scope}]` : ''}=${t.value}`).join(' ') + more(m.tokens.length, maxTokens, 'tokens'));
  const notes = m.diagnostics.filter(d => d.code === 'not_executed' || d.code === 'limit');
  if (notes.length) lines.push('notes: ' + notes.map(d => `${d.code} ${d.path ?? ''}`.trim()).join('; '));
  return lines.join('\n');
}
export function queryComponent(m: Manifest, name: string) {
  const found = m.components.find(c => c.name === name);
  if (!found) throw new CanvasError('unknown_component', `no project component named ${name}; known: ${m.components.slice(0, 12).map(c => c.name).join(', ')}`);
  return { ...structuredClone(found), sha256: m.files.find(f => f.path === found.path)?.sha256 ?? null };
}
export function queryTokens(m: Manifest, options: { prefix?: string; kind?: Token['kind']; limit?: number } = {}): Token[] {
  return m.tokens.filter(t => (!options.prefix || t.name.startsWith(options.prefix)) && (!options.kind || t.kind === options.kind)).slice(0, options.limit ?? 200).map(t => structuredClone(t));
}
// Kit names a recipe may use. SwiftUI and AppKit spellings resolve through the catalog's aliases.
export function kitType(name: string): string | undefined { const type = canonicalType(name); return Object.hasOwn(catalog, type) ? type : undefined; }
/**
 * Expands a discovered native recipe into a compact node tree of kit components. A view the
 * scan could not map (or a custom view without a recipe) becomes a visibly labeled group box:
 * an approximation, never a silent gap.
 */
export function recipeTemplate(m: Manifest, name: string, options: { prefix: string; depth?: number }): CompactNode {
  const root = m.components.find(c => c.name === name);
  if (!root?.recipe) throw new CanvasError('unknown_component', `no native recipe for ${name}`);
  let counter = 0;
  const build = (node: RecipeNode, depth: number): CompactNode => {
    const id = `${options.prefix}-${++counter}`;
    if (node.type === 'ref') {
      const target = m.components.find(c => c.name === node.ref)?.recipe;
      if (target && depth > 0) return build(target, depth - 1);
      return { id, type: 'GroupBox', props: { title: `${node.ref ?? 'view'} (unmapped)` }, kids: [] };
    }
    const type = kitType(node.type) ?? 'GroupBox';
    const kids = node.kids?.map(k => build(k, depth));
    return { id, type, ...(node.props && Object.keys(node.props).length ? { props: { ...node.props } } : {}), ...(kids ? { kids } : {}) };
  };
  return build(root.recipe, options.depth ?? 3);
}
const accentRank = (name: string) => /(^|[-._])accent($|[-._])/i.test(name) ? 0 : /(^|[-._])primary($|[-._])/i.test(name) ? 1 : /(^|[-._])brand($|[-._])/i.test(name) ? 2 : 3;
function hex6(value: string): string | null {
  const v = value.trim().toLowerCase();
  let m = /^#([0-9a-f]{6})$/.exec(v); if (m) return '#' + m[1];
  m = /^#([0-9a-f])([0-9a-f])([0-9a-f])$/.exec(v); if (m) return '#' + m[1] + m[1] + m[2] + m[2] + m[3] + m[3];
  m = /^rgba?\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})/.exec(v);
  return m && [m[1], m[2], m[3]].every(n => Number(n) <= 255) ? '#' + [m[1], m[2], m[3]].map(n => Number(n).toString(16).padStart(2, '0')).join('') : null;
}
/**
 * The only token-to-kit mapping: an accent color. Everything else in the project's design
 * system stays out of the preview, which is why a token-only preview is labeled an approximation.
 */
export function kitTokenProps(m: Manifest): { accent?: string; source?: string } {
  const candidates = m.tokens.filter(t => t.kind === 'color' && !t.scope && accentRank(t.name) < 3 && hex6(t.value)).sort((a, b) => accentRank(a.name) - accentRank(b.name) || (a.name < b.name ? -1 : 1));
  return candidates.length ? { accent: hex6(candidates[0].value)!, source: candidates[0].name } : {};
}
