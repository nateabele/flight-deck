import { z } from 'zod';
import type { PreviewNode } from './protocol.ts';
// Screens and viewports are declared once, in the document root's props, so a checkpoint of the root freezes them
// with the tree: `screens` ([{id,label}]) name existing nodes, `viewports` ([{id,profile,width,height}]) are the
// sizes a comp is shown at, and `defaultScreen`/`defaultViewport` pick the entry. Ids become file names
// (`<screen>@<viewport>.html`, `snapshot@<screen>-<viewport>.png`), so they are short path-safe words.
export const DECLARATION_KEYS = ['screens', 'viewports', 'defaultScreen', 'defaultViewport'] as const;
export const MAX_SCREENS = 32, MAX_VIEWPORTS = 16;
const safeId = z.string().regex(/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/, 'ids are 1-64 letters, digits, - or _');
const screenSchema = z.strictObject({ id: safeId, label: z.string().min(1).max(200) });
const viewportSchema = z.strictObject({ id: safeId, profile: z.string().regex(/^[A-Za-z0-9][A-Za-z0-9 ._-]{0,63}$/, 'profile is a short label'),
  width: z.number().int().min(100).max(4096), height: z.number().int().min(100).max(8192) });
export type Screen = z.infer<typeof screenSchema>;
export type Viewport = z.infer<typeof viewportSchema>;
export type Declaration = { screens: Screen[]; viewports: Viewport[]; defaultScreen: string | null; defaultViewport: string | null };
export const emptyDeclaration = (): Declaration => ({ screens: [], viewports: [], defaultScreen: null, defaultViewport: null });
const declares = (root: PreviewNode) => DECLARATION_KEYS.some(key => Object.hasOwn(root.props, key));
function unique(ids: string[], what: string): string | null {
  return new Set(ids).size === ids.length ? null : `duplicate ${what} id`;
}
/** Why `root`'s declaration is not acceptable, or null. A root that declares nothing is always acceptable. */
export function declarationIssue(root: PreviewNode, nodes: Record<string, PreviewNode>): string | null {
  if (!declares(root)) return null;
  const p = root.props;
  const screens = z.array(screenSchema).max(MAX_SCREENS).safeParse(p.screens ?? []);
  if (!screens.success) return 'screens: ' + screens.error.issues[0].message + ' (' + screens.error.issues[0].path.join('.') + ')';
  const viewports = z.array(viewportSchema).max(MAX_VIEWPORTS).safeParse(p.viewports ?? []);
  if (!viewports.success) return 'viewports: ' + viewports.error.issues[0].message + ' (' + viewports.error.issues[0].path.join('.') + ')';
  // File names are `<screen>@<viewport>.html` and `snapshot@<screen>-<viewport>.png`. IDs that differ only by case would share a file
  // on a case-insensitive disk, and a hyphen inside an ID would let two different pairs share one snapshot name: refuse both here,
  // so no accepted declaration can make two outputs land on the same name.
  const duplicate = unique(screens.data.map(s => s.id.toLowerCase()), 'screen (ignoring case)') ?? unique(viewports.data.map(v => v.id.toLowerCase()), 'viewport (ignoring case)');
  if (duplicate) return duplicate;
  const seen = new Map<string, string>();
  for (const s of screens.data) for (const v of viewports.data) {
    const name = `${s.id}-${v.id}`.toLowerCase(), other = seen.get(name);
    if (other) return `snapshot names collide: ${other} and ${s.id}@${v.id} would both be snapshot@${name}.png`;
    seen.set(name, `${s.id}@${v.id}`);
  }
  const ids = new Set(screens.data.map(s => s.id));
  for (const id of ids) {
    if (!Object.hasOwn(nodes, id)) return `screen "${id}" names no node`;
    if (id === root.id) return `screen "${id}" is the document root, not a screen of it`;
  }
  // A screen inside another screen would be drawn twice and could not be told apart on its own page.
  for (const id of ids) {
    const stack = [...nodes[id].children];
    for (let next = stack.pop(); next !== undefined; next = stack.pop()) {
      if (ids.has(next)) return `screen "${next}" is inside screen "${id}"`;
      stack.push(...(nodes[next]?.children ?? []));
    }
  }
  for (const [key, pool] of [['defaultScreen', ids], ['defaultViewport', new Set(viewports.data.map(v => v.id))]] as const) {
    const value = p[key];
    if (value === undefined) continue;
    if (typeof value !== 'string' || !pool.has(value)) return `${key} "${String(value)}" is not declared`;
  }
  return null;
}
/** The captured declaration of a document root, defaults resolved (first declared when none is named). Invalid input reads as none. */
export function declarationOf(root: PreviewNode | undefined, nodes: Record<string, PreviewNode>): Declaration {
  if (!root || !declares(root) || declarationIssue(root, nodes)) return emptyDeclaration();
  const screens = (root.props.screens ?? []) as Screen[], viewports = (root.props.viewports ?? []) as Viewport[];
  return { screens: structuredClone(screens), viewports: structuredClone(viewports),
    defaultScreen: (root.props.defaultScreen as string | undefined) ?? screens[0]?.id ?? null,
    defaultViewport: (root.props.defaultViewport as string | undefined) ?? viewports[0]?.id ?? null };
}
