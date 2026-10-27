import type { DocumentState, PreviewNode } from '../engine/protocol.ts';
import { validateDocument } from '../engine/model.ts';
import { controlIdentity } from './state.ts';

const tags: Record<string, string> = {
  document: 'main', VStack: 'div', HStack: 'div', ZStack: 'div', text: 'span', Text: 'span',
  Button: 'button', TextField: 'input', SearchField: 'input', SecureField: 'input', TextEditor: 'textarea',
  Toggle: 'input', Checkbox: 'input', Picker: 'select', Option: 'option', DisclosureGroup: 'details',
  Summary: 'summary', ScrollView: 'div', Divider: 'hr', ProgressView: 'progress', Spacer: 'div',
};
const textTypes = new Set(['text', 'Text', 'Button', 'Option', 'Summary']);
const stackTypes = new Set(['document', 'VStack', 'HStack', 'ZStack']);
const resetKeys = ['valueReset', 'value', 'checked'] as const;
type LayoutKey = 'width' | 'height' | 'gap' | 'padding';

type PreparedProps = {
  className: string;
  styles: Record<LayoutKey | 'display' | 'flexDirection' | 'overflow' | 'flex', string>;
  text: string | null;
  accessibilityLabel: string | null;
  disabled: boolean;
  input: { type: string; defaultValue: string; checked: boolean } | null;
  field: { value: string; placeholder: string } | null;
  optionValue: string | null;
  selection: string | null;
  expanded: boolean;
};
export type RenderNode = {
  node: PreviewNode;
  tag: string;
  identity: string;
  resetFingerprint: string[];
  props: PreparedProps;
};
export type RenderPlan = { state: DocumentState; nodes: Map<string, RenderNode> };

function layout(node: PreviewNode, key: LayoutKey): string {
  const value = node.props[key];
  if (value === undefined) return '';
  if (typeof value !== 'number' || !Number.isFinite(value) || value < 0 || value > 10000) {
    throw new Error(`invalid_layout: ${key}`);
  }
  return `${value}px`;
}

export function createRenderPlan(input: DocumentState): RenderPlan {
  // Freeze the input boundary before coercion. A late supported node may contain JSON
  // values whose String conversion throws; none may reach a partially patched live tree.
  const state = structuredClone(input);
  validateDocument(state);
  const nodes = new Map<string, RenderNode>();
  for (const node of Object.values(state.nodes)) {
    if (!Object.hasOwn(tags, node.type)) throw new Error(`unsupported_component: ${node.type}`);
    const tag = tags[node.type];
    const p = node.props;
    const inputType = tag === 'input'
      ? node.type === 'SecureField' ? 'password'
        : node.type === 'SearchField' ? 'search'
          : ['Toggle', 'Checkbox'].includes(node.type) ? 'checkbox' : String(p.inputType ?? 'text')
      : null;
    if (node.type === 'TextField' && !['text', 'email', 'number', 'url', 'tel'].includes(inputType!)) {
      throw new Error('unsupported input type');
    }
    // Every conversion consumed by the live phase belongs here, including identity,
    // reset comparison and browser property values. Unknown unused props remain opaque.
    nodes.set(node.id, {
      node, tag, identity: controlIdentity(node),
      resetFingerprint: resetKeys.map(key => JSON.stringify(p[key] ?? null)),
      props: {
        className: `canvas-${node.type}`,
        styles: {
          display: stackTypes.has(node.type) ? 'flex' : '',
          flexDirection: node.type === 'HStack' ? 'row' : 'column',
          width: layout(node, 'width'), height: layout(node, 'height'),
          gap: layout(node, 'gap'), padding: layout(node, 'padding'),
          overflow: node.type === 'ScrollView' ? 'auto' : '',
          flex: node.type === 'Spacer' ? '1' : '',
        },
        text: textTypes.has(node.type) && !node.children.length ? String(p.text ?? p.label ?? '') : null,
        accessibilityLabel: typeof p.accessibilityLabel === 'string' ? p.accessibilityLabel : null,
        disabled: p.disabled === true,
        input: inputType === null ? null : {
          type: inputType, defaultValue: String(p.defaultValue ?? ''), checked: Boolean(p.checked ?? false),
        },
        field: tag === 'input' || tag === 'textarea'
          ? { value: String(p.value ?? p.defaultValue ?? ''), placeholder: String(p.placeholder ?? '') }
          : null,
        optionValue: tag === 'option' ? String(p.value ?? p.text ?? '') : null,
        selection: tag === 'select' && typeof p.value === 'string' ? p.value : null,
        expanded: p.expanded === true,
      },
    });
  }
  return { state, nodes };
}
