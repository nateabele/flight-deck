import type { DocumentState, PreviewNode } from '../src/engine/protocol.ts';
import { canonicalType } from '../src/kit/catalog.ts';
// A stand-in for the HTML a model writes for the legacy Visual Companion: one element per line,
// indented, with presentation as classes and inline layout. It is a deterministic emitter over the
// same semantic document, so the legacy output and the canvas document describe the same screen.
// It is a modeled comparator, not output captured from a model.
const esc = (v: unknown) => String(v).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/"/g, '&quot;');
function style(p: Record<string, unknown>): string {
  const css: string[] = [];
  for (const [key, prop] of [['width', 'width'], ['height', 'height'], ['gap', 'gap'], ['padding', 'padding']] as const) if (typeof p[key] === 'number') css.push(`${prop}:${p[key]}px`);
  if (typeof p.accent === 'string') css.push(`--accent:${p.accent}`);
  return css.length ? ` style="${css.join(';')}"` : '';
}
export function legacyHtml(state: DocumentState, rootId = state.rootId): string {
  const lines: string[] = [];
  const emit = (node: PreviewNode, depth: number) => {
    const type = canonicalType(node.type), p = node.props, pad = '  '.repeat(depth), dis = p.disabled === true ? ' disabled' : '';
    const kids = node.children.map(c => state.nodes[c]);
    const open = (tag: string, cls: string, extra = '') => { lines.push(`${pad}<${tag} class="${cls}"${extra}${style(p)}>`); kids.forEach(k => emit(k, depth + 1)); lines.push(`${pad}</${tag}>`); };
    const leaf = (html: string) => lines.push(pad + html);
    if (type === 'Text' || type === 'text') leaf(`<span class="${esc(p.style ?? 'body')}"${style(p)}>${esc(p.text ?? '')}</span>`);
    else if (type === 'Label') leaf(`<label for="${esc(p.forId)}">${esc(p.text ?? '')}</label>`);
    else if (type === 'Button') leaf(`<button class="btn${p.role === 'default' ? ' btn-default' : p.role === 'destructive' ? ' btn-danger' : ''}${p.style ? ' ' + esc(p.style) : ''}"${dis}>${esc(p.title ?? '')}</button>`);
    else if (type === 'TextField' || type === 'SearchField') leaf(`<input class="field" type="${type === 'SearchField' ? 'search' : 'text'}" id="${esc(node.id)}" placeholder="${esc(p.placeholder ?? '')}" value="${esc(p.defaultValue ?? '')}"${dis}>`);
    else if (type === 'Checkbox' || type === 'Toggle') leaf(`<input class="${type === 'Toggle' ? 'switch' : 'check'}" type="checkbox" id="${esc(node.id)}"${p.checked ? ' checked' : ''}${dis}>`);
    else if (type === 'Slider') leaf(`<input class="slider" type="range" min="${p.min}" max="${p.max}" step="${p.step}" value="${p.value}"${dis}>`);
    else if (type === 'ProgressView') leaf(`<progress min="${p.min}" max="${p.max}" value="${p.value}"></progress>`);
    else if (type === 'SegmentedControl') open('div', 'segmented');
    else if (type === 'Segment') leaf(`<button class="seg${p.selected ? ' selected' : ''}" data-value="${esc(p.value)}">${esc(p.text ?? '')}</button>`);
    else if (type === 'Picker') open('select', 'picker', dis);
    else if (type === 'Option') leaf(`<option value="${esc(p.value)}">${esc(p.text ?? '')}</option>`);
    else if (type === 'Table') open('table', 'table');
    else if (type === 'TableRow') open('tr', 'row');
    else if (type === 'TableCell') leaf(`<td>${esc(p.text ?? '')}</td>`);
    else if (type === 'List') open('ul', 'list');
    else if (type === 'ListRow') open('li', 'list-row');
    else if (type === 'GroupBox') { lines.push(`${pad}<fieldset class="group"${style(p)}>`); lines.push(`${pad}  <legend>${esc(p.title ?? '')}</legend>`); kids.forEach(k => emit(k, depth + 1)); lines.push(`${pad}</fieldset>`); }
    else open('div', type === 'HStack' || type === 'Toolbar' ? 'hstack' : 'vstack' + (type === 'Sidebar' ? ' sidebar' : type === 'Window' ? ' window' : ''), p.appearance ? ` data-appearance="${esc(p.appearance)}"` : '');
  };
  emit(state.nodes[rootId], 0);
  return lines.join('\n') + '\n';
}
export type Patch = { old_string: string; new_string: string };
const count = (haystack: string, needle: string) => needle ? haystack.split(needle).length - 1 : 0;
// The smallest valid single Edit-tool call from `before` to `after`: changed lines (each with its
// newline, so a deletion leaves no blank line), widened with preceding context only until
// `old_string` is unique in the file.
const lines = (text: string) => text.match(/[^\n]*\n|[^\n]+$/g) ?? [];
export function minimalPatch(before: string, after: string): Patch {
  const a = lines(before), b = lines(after);
  let start = 0; while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let endA = a.length, endB = b.length; while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA--; endB--; }
  let from = start, oldText = a.slice(from, endA).join(''), newText = b.slice(from, endB).join('');
  const widen = () => { from--; oldText = a.slice(from, endA).join(''); newText = b.slice(from, endB).join(''); };
  // A pure insertion has nothing to match: anchor on the line before it.
  if (!oldText && from > 0) widen();
  while (count(before, oldText) !== 1 && from > 0) widen();
  return { old_string: oldText, new_string: newText };
}
export function applyPatch(text: string, patch: Patch): string {
  if (count(text, patch.old_string) !== 1) throw new Error('old_string must match exactly once');
  return text.replace(patch.old_string, () => patch.new_string);
}
