import type { Component, Token } from './manifest.ts';
// Static scans of web project text. Nothing here runs project code: CSS and JSON are
// parsed as text, and component interfaces are read from declarations by pattern.
export function classifyValue(name: string, value: string): Token['kind'] {
  if (/^#[0-9a-f]{3,8}$/i.test(value) || /^(rgb|hsl|oklch|oklab|lab|lch|color)a?\(/i.test(value)) return 'color';
  if (/^-?\d*\.?\d+(px|rem|em|%|vh|vw|pt|ch)$/.test(value)) return 'dimension';
  if (/shadow/i.test(name) || /^-?\d+(px)?\s+-?\d+(px)?\s+.*(rgba?\(|#)/.test(value)) return 'shadow';
  if (/font|family/i.test(name) || /\b(sans-serif|serif|monospace)\b/.test(value)) return 'font';
  return 'other';
}
const stripComments = (css: string) => css.replace(/\/\*[\s\S]*?\*\//g, '');
// Rules at any at-rule depth. A brace scan, not a CSS parser: enough to attribute a custom
// property to its selector.
function rules(css: string, out: { selector: string; body: string }[] = []) {
  let i = 0;
  while (i < css.length) {
    const open = css.indexOf('{', i);
    if (open < 0) break;
    let depth = 1, j = open + 1;
    while (j < css.length && depth) { if (css[j] === '{') depth++; else if (css[j] === '}') depth--; j++; }
    const selector = css.slice(i, open).trim().replace(/\s+/g, ' '), inner = css.slice(open + 1, j - 1);
    if (selector.startsWith('@')) rules(inner, out); else out.push({ selector, body: inner });
    i = j;
  }
  return out;
}
const themeSelector = /(:root|\bhtml\b|\bbody\b|\[data-theme|\.dark\b|\.light\b|\.theme-)/;
export function parseCssTokens(text: string, path: string): Token[] {
  const tokens: Token[] = [], seen = new Set<string>();
  for (const rule of rules(stripComments(text))) {
    if (!themeSelector.test(rule.selector)) continue;
    const scope = rule.selector === ':root' ? undefined : rule.selector.slice(0, 80);
    for (const m of rule.body.matchAll(/--([\w-]+)\s*:\s*([^;}]+)/g)) {
      const name = m[1], value = m[2].trim().slice(0, 512), key = `${name}\u0000${scope ?? ''}`;
      if (seen.has(key) || tokens.length >= 1000) continue;
      seen.add(key); tokens.push({ name, value, kind: classifyValue(name, value), path, ...(scope ? { scope } : {}) });
    }
  }
  return tokens;
}
export function parseJsonTokens(text: string, path: string): Token[] {
  const tokens: Token[] = [];
  const walk = (node: unknown, trail: string[]) => {
    if (tokens.length >= 1000 || trail.length > 16 || node === null || typeof node !== 'object') return;
    const record = node as Record<string, unknown>, leaf = record.$value ?? record.value;
    if (leaf !== undefined && (typeof leaf === 'string' || typeof leaf === 'number')) {
      const name = trail.join('.'), value = String(leaf).slice(0, 512);
      tokens.push({ name, value, kind: classifyValue(name, value), path }); return;
    }
    for (const [key, child] of Object.entries(record)) if (!key.startsWith('$')) walk(child, [...trail, key]);
  };
  walk(JSON.parse(text), []);
  return tokens.filter(t => t.name.length > 0);
}
export function frameworksFromPackage(text: string): string[] {
  const pkg = JSON.parse(text) as Record<string, Record<string, string> | undefined>;
  const deps = { ...pkg.dependencies, ...pkg.devDependencies, ...pkg.peerDependencies };
  const found = new Set<string>();
  for (const [name, framework] of Object.entries({ react: 'react', vue: 'vue', svelte: 'svelte', '@angular/core': 'angular', 'solid-js': 'solid' })) if (Object.hasOwn(deps, name)) found.add(framework);
  return [...found];
}
// Splits a TypeScript member list at depth zero. `=>` is an arrow, not a closing bracket.
function members(body: string): string[] {
  const parts: string[] = [];
  let depth = 0, quote = '', current = '';
  for (let i = 0; i < body.length; i++) {
    const c = body[i];
    if (quote) { current += c; if (c === quote && body[i - 1] !== '\\') quote = ''; continue; }
    if (c === '"' || c === "'" || c === '`') { quote = c; current += c; continue; }
    if (c === '=' && body[i + 1] === '>') { current += '=>'; i++; continue; }
    if ('([{<'.includes(c)) depth++;
    if (')]}>'.includes(c)) depth--;
    if (depth === 0 && (c === ';' || c === ',' || c === '\n')) { if (current.trim()) parts.push(current.trim()); current = ''; continue; }
    current += c;
  }
  if (current.trim()) parts.push(current.trim());
  return parts;
}
function typedProps(body: string): Component['props'] {
  const props: Component['props'] = [];
  for (const part of members(body)) {
    const m = /^(?:readonly\s+)?([\w$]+)(\?)?\s*:\s*([\s\S]+)$/.exec(part);
    if (m && props.length < 64) props.push({ name: m[1], type: m[3].trim().replace(/\s+/g, ' ').slice(0, 200), optional: m[2] === '?' });
  }
  return props;
}
function balanced(text: string, open: number): string {
  let depth = 0;
  for (let i = open; i < text.length; i++) { if (text[i] === '{') depth++; else if (text[i] === '}' && --depth === 0) return text.slice(open + 1, i); }
  return text.slice(open + 1);
}
const pascal = /^[A-Z][A-Za-z0-9]*$/;
export function parseReactComponent(text: string, file: string): Pick<Component, 'name' | 'props'> | null {
  const base = file.split('/').pop()!.replace(/\.[jt]sx?$/, '');
  const declared = [...text.matchAll(/export\s+(?:default\s+)?(?:async\s+)?function\s+([A-Z]\w*)/g), ...text.matchAll(/export\s+const\s+([A-Z]\w*)\s*[:=]/g), ...text.matchAll(/export\s+default\s+([A-Z]\w*)\s*;?/g)].map(m => m[1]);
  const name = declared.includes(base) ? base : declared[0] ?? (pascal.test(base) && /\breturn\b|=>\s*[(<]/.test(text) ? base : undefined);
  if (!name) return null;
  const iface = new RegExp(`(?:interface\\s+${name}Props\\b[^{]*|type\\s+${name}Props\\s*=\\s*)\\{`).exec(text);
  return { name, props: iface ? typedProps(balanced(text, iface.index + iface[0].length - 1)) : [] };
}
export function parseVueComponent(text: string, file: string): Pick<Component, 'name' | 'props'> | null {
  const name = file.split('/').pop()!.replace(/\.vue$/, '');
  if (!pascal.test(name)) return null;
  const generic = /defineProps\s*<\s*\{/.exec(text);
  if (generic) return { name, props: typedProps(balanced(text, generic.index + generic[0].length - 1)) };
  const list = /defineProps\s*\(\s*\[([^\]]*)\]/.exec(text);
  if (list) return { name, props: [...list[1].matchAll(/['"]([\w$]+)['"]/g)].map(m => ({ name: m[1], type: 'unknown', optional: false })) };
  return { name, props: [] };
}
export function parseSvelteComponent(text: string, file: string): Pick<Component, 'name' | 'props'> | null {
  const name = file.split('/').pop()!.replace(/\.svelte$/, '');
  if (!pascal.test(name)) return null;
  return { name, props: [...text.matchAll(/export\s+let\s+([\w$]+)\s*(=[^;\n]*)?/g)].slice(0, 64).map(m => ({ name: m[1], type: 'unknown', optional: m[2] !== undefined })) };
}
