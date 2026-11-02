import type { Component, RecipeNode } from './manifest.ts';
import { kitType } from './manifest.ts';
// Static scans of Swift text. SwiftUI view bodies and AppKit member lists map onto the HTML
// kit's semantic catalog. This reads declarations only; it compiles and runs nothing, so
// custom drawing, modifiers and logic are outside the recipe by design.
const MAX_NODES = 64, MAX_DEPTH = 8;
// Replaces comments and string bodies with blanks of the same length (string text is
// returned separately), so brace and paren matching cannot be fooled by either.
function mask(source: string): { code: string; strings: Map<number, string> } {
  let code = '';
  const strings = new Map<number, string>();
  for (let i = 0; i < source.length;) {
    if (source.startsWith('//', i)) { const end = source.indexOf('\n', i); const stop = end < 0 ? source.length : end; code += ' '.repeat(stop - i); i = stop; continue; }
    if (source.startsWith('/*', i)) { const end = source.indexOf('*/', i + 2); const stop = end < 0 ? source.length : end + 2; code += source.slice(i, stop).replace(/[^\n]/g, ' '); i = stop; continue; }
    if (source[i] === '"') {
      const triple = source.startsWith('"""', i), quote = triple ? '"""' : '"';
      let j = i + quote.length;
      while (j < source.length && !source.startsWith(quote, j)) j += source[j] === '\\' ? 2 : 1;
      const stop = Math.min(source.length, j + quote.length);
      strings.set(i, source.slice(i + quote.length, j));
      code += '"' + ' '.repeat(Math.max(0, stop - i - 2)) + '"'; i = stop; continue;
    }
    code += source[i++];
  }
  return { code, strings };
}
function match(code: string, open: number, a: string, b: string): number {
  let depth = 0;
  for (let i = open; i < code.length; i++) { if (code[i] === a) depth++; else if (code[i] === b && --depth === 0) return i; }
  return code.length;
}
// Extra SwiftUI spellings that have a faithful kit counterpart.
const extra: Record<string, string> = { Section: 'GroupBox', LazyVStack: 'VStack', LazyHStack: 'HStack', NavigationStack: 'VStack', TabView: 'VStack', Menu: 'PopUpButton', Link: 'Button', NavigationLink: 'Button' };
const transparent = new Set(['Group', 'ForEach', 'EmptyView', 'AnyView']);
const containers = new Set(['VStack', 'HStack', 'ZStack', 'Form', 'GroupBox', 'ScrollView', 'NavigationSplitView', 'Toolbar', 'Sidebar', 'Window', 'Sheet', 'Popover', 'DisclosureGroup', 'List']);
const titleProp: Record<string, string> = { Text: 'text', Label: 'text', Button: 'title', Toggle: 'title', TextField: 'placeholder', SearchField: 'placeholder', SecureField: 'placeholder', Picker: 'title', Slider: 'title', Stepper: 'title', GroupBox: 'title', DisclosureGroup: 'title', ProgressView: 'title', PopUpButton: 'title' };
function leadingLiteral(code: string, strings: Map<number, string>, start: number, end: number): string | undefined {
  const q = code.slice(start, end).search(/\S/);
  if (q < 0 || code[start + q] !== '"') return undefined;
  const text = strings.get(start + q);
  return text !== undefined && !text.includes('\\(') && text.length <= 200 ? text : undefined;
}
class Budget { nodes = 0; }
// Statement-level views of a block. A capitalized name at the start of a statement is a view;
// `.modifier(...)` chains and lowercase control flow are skipped, not interpreted.
function views(code: string, strings: Map<number, string>, from: number, to: number, depth: number, budget: Budget): RecipeNode[] {
  const out: RecipeNode[] = [];
  let atStart = true;
  for (let i = from; i < to && budget.nodes < MAX_NODES;) {
    const c = code[i];
    if (c === '\n' || c === ';' || c === '{' || c === '}') { atStart = true; i++; continue; }
    if (/\s/.test(c)) { i++; continue; }
    const word = /^[A-Za-z_][A-Za-z0-9_]*/.exec(code.slice(i, i + 80));
    if (!word) { atStart = false; i++; continue; }
    const name = word[0];
    if (!atStart || !/^[A-Z]/.test(name)) { atStart = false; i += name.length; continue; }
    atStart = false;
    let j = i + name.length, args: [number, number] | null = null, closure: [number, number] | null = null;
    if (code[j] === '(') { const end = match(code, j, '(', ')'); args = [j + 1, end]; j = end + 1; }
    let k = j; while (k < to && /[ \t]/.test(code[k])) k++;
    if (code[k] === '{') { const end = match(code, k, '{', '}'); closure = [k + 1, end]; j = end + 1; }
    // Modifier chains, including those on the next lines, are presentation we do not model.
    for (;;) {
      let m = j; while (m < to && /\s/.test(code[m])) m++;
      if (code[m] !== '.' || !/[a-z]/.test(code[m + 1] ?? '')) break;
      m++; while (/[A-Za-z0-9_]/.test(code[m] ?? '')) m++;
      if (code[m] === '(') m = match(code, m, '(', ')') + 1;
      let n = m; while (n < to && /[ \t]/.test(code[n])) n++;
      if (code[n] === '{') n = match(code, n, '{', '}') + 1; else n = m;
      j = n;
    }
    i = j;
    if (name === 'EmptyView') continue;
    const inner = closure ? (): RecipeNode[] => views(code, strings, closure![0], closure![1], depth + 1, budget) : () => [];
    if (transparent.has(name)) { if (depth < MAX_DEPTH) out.push(...inner()); continue; }
    const type = Object.hasOwn(extra, name) ? extra[name] : kitType(name);
    if (!type) { budget.nodes++; out.push({ type: 'ref', ref: name }); continue; }
    budget.nodes++;
    const node: RecipeNode = { type };
    const literal = args ? leadingLiteral(code, strings, args[0], args[1]) : undefined;
    const prop = titleProp[type];
    if (literal !== undefined && prop) node.props = { [prop]: literal };
    if (containers.has(type) && closure && depth < MAX_DEPTH) {
      let kids = inner();
      if (type === 'List') kids = kids.map(kid => ({ type: 'ListRow', kids: [kid] }));
      node.kids = kids;
    } else if (type === 'Picker' && closure) {
      node.kids = inner().filter(k => k.type === 'Text' && k.props?.text !== undefined).map(k => ({ type: 'Option', props: { text: k.props!.text, value: k.props!.text } }));
    } else if (closure && prop && !node.props) {
      // `Button { Text("Save") }`: the first literal label inside the closure names the control.
      const label = views(code, strings, closure[0], closure[1], depth + 1, new Budget()).find(v => v.type === 'Text' && v.props?.text !== undefined);
      if (label) node.props = { [prop]: label.props!.text };
    }
    out.push(node);
  }
  return out;
}
const attributesToSkip = /@(State|StateObject|ObservedObject|EnvironmentObject|Environment|FocusState|Namespace|GestureState|ScaledMetric|AppStorage|SceneStorage)\b/;
function typeMembers(code: string, bodyStart: number, bodyEnd: number): Component['props'] {
  // Depth-one text of the type: nested blocks (bodies, closures) are blanked out.
  let flat = '', depth = 0;
  for (let i = bodyStart; i < bodyEnd; i++) {
    const c = code[i];
    if (c === '{') { depth++; if (depth === 1) { flat += '{}'; continue; } }
    if (c === '}') { depth--; continue; }
    if (depth === 0) flat += c;
  }
  const props: Component['props'] = [];
  for (const line of flat.split('\n')) {
    const m = /^\s*((?:@\w+(?:\([^)]*\))?\s+)*)(?:(public|internal|fileprivate|private)\s+)?(let|var)\s+(\w+)\s*:\s*([^=\n{]+?)\s*(=.*)?$/.exec(line);
    if (!m || m[4] === 'body' || m[2] === 'private' || m[2] === 'fileprivate' || attributesToSkip.test(m[1])) continue;
    const type = m[5].trim(), binding = /@Binding\b/.test(m[1]);
    props.push({ name: m[4], type: binding ? `Binding<${type}>` : type, optional: type.endsWith('?') || m[6] !== undefined });
  }
  return props.slice(0, 64);
}
export function parseSwiftUI(source: string): { name: string; props: Component['props']; recipe: RecipeNode }[] {
  const { code, strings } = mask(source), found: { name: string; props: Component['props']; recipe: RecipeNode }[] = [];
  for (const m of code.matchAll(/\bstruct\s+(\w+)\s*(?:<[^>{]*>)?\s*:\s*([^{]*)\{/g)) {
    if (!/\bView\b/.test(m[2])) continue;
    const open = m.index! + m[0].length - 1, end = match(code, open, '{', '}');
    const bodyDecl = /\bvar\s+body\s*:\s*some\s+View\s*\{/.exec(code.slice(open, end));
    let tree: RecipeNode[] = [];
    if (bodyDecl) {
      const bodyOpen = open + bodyDecl.index + bodyDecl[0].length - 1;
      tree = views(code, strings, bodyOpen + 1, match(code, bodyOpen, '{', '}'), 0, new Budget());
    }
    found.push({ name: m[1], props: typeMembers(code, open + 1, end), recipe: tree.length === 1 ? tree[0] : { type: 'VStack', kids: tree } });
  }
  return found;
}
export function parseAppKit(source: string): { name: string; recipe: RecipeNode }[] {
  const { code } = mask(source), found: { name: string; recipe: RecipeNode }[] = [];
  for (const m of code.matchAll(/\b(?:final\s+)?class\s+(\w+)\s*:\s*(NS\w+)[^{]*\{/g)) {
    const open = m.index! + m[0].length - 1, end = match(code, open, '{', '}');
    const kids: RecipeNode[] = [];
    for (const member of code.slice(open + 1, end).matchAll(/\b(?:let|var)\s+\w+\s*(?::\s*(NS\w+))?\s*=\s*(NS\w+)\s*\(/g)) {
      const type = kitType(member[2]);
      if (type && kids.length < MAX_NODES) kids.push({ type });
    }
    found.push({ name: m[1], recipe: { type: 'VStack', kids } });
  }
  return found;
}
