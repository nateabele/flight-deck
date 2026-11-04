import { resourceReferenceSchema } from '../engine/protocol.ts';
import type { PreviewNode, Json } from '../engine/protocol.ts';
import { MAX_HTML_BYTES } from '../project/html.ts';
export const KIT_VERSION = 'apple-kit-1.4.0';
export const RENDERER_VERSION = 'canvas-renderer-2.6.3';
export const PROFILE_IDS = ['macOS-15-v2', 'macOS-26-v2'] as const;
type Rule = 'string' | 'boolean' | 'number' | 'value' | 'length' | 'id' | 'color' | 'resources' | 'nodes' | 'html' | readonly string[];
type Recipe = { tag: string; props?: Record<string, Rule>; styles?: readonly string[]; parent?: readonly string[]; children?: readonly string[]; leaf?: boolean; upstream?: string; };
const value = { value: 'value', defaultValue: 'value' } as const;
const field = { ...value, placeholder: 'string', readOnly: 'boolean', maxLength: 'length' } as const;
const range = { ...value, min: 'number', max: 'number', step: 'number' } as const;
const choice = { ...value, selected: 'boolean' } as const;
// `navigate: <screenId>` turns an activated control into a flow link. Only controls a person activates take it: a Button (which is also how
// toolbar items and links are drawn), a list or table row, and a segment. Containers, fields and plain choices (radio, toggle) are not navigation.
const navigates = { navigate: 'id' } as const;
export const catalog: Record<string, Recipe> = {
  NavigationSplitView: { tag: 'div', props: { columnVisibility: ['all', 'detailOnly'] } },
  document: { tag: 'main' }, VStack: { tag: 'div' }, HStack: { tag: 'div' }, ZStack: { tag: 'div' },
  Form: { tag: 'section', styles: ['grouped', 'plain'] }, GroupBox: { tag: 'fieldset' },
  Text: { tag: 'span', styles: ['body', 'headline', 'title', 'caption', 'monospaced'] }, text: { tag: 'span', leaf: true },
  Label: { tag: 'label', props: { forId: 'id' } },
  Button: { tag: 'button', styles: ['bordered', 'borderless', 'plain'], props: { role: ['default', 'cancel', 'destructive', 'normal'], ...navigates }, upstream: 'p-btn' },
  TextField: { tag: 'input', props: { ...field, inputType: ['text', 'email', 'number', 'url', 'tel'] }, leaf: true, styles: ['roundedBorder', 'plain'], upstream: 'p-form-text' },
  SearchField: { tag: 'input', props: field, leaf: true, styles: ['roundedBorder', 'plain'], upstream: 'p-form-text' },
  SecureField: { tag: 'input', props: field, leaf: true, styles: ['roundedBorder', 'plain'], upstream: 'p-form-text' },
  TextEditor: { tag: 'textarea', props: field, leaf: true, styles: ['bordered', 'plain'] },
  Checkbox: { tag: 'input', props: { checked: 'boolean', defaultChecked: 'boolean' }, leaf: true },
  Toggle: { tag: 'input', props: { checked: 'boolean', defaultChecked: 'boolean' }, leaf: true, styles: ['switch', 'checkbox'] },
  RadioGroup: { tag: 'div', props: choice, children: ['RadioButton'] },
  RadioButton: { tag: 'button', props: choice, parent: ['RadioGroup'] },
  Slider: { tag: 'input', props: range, leaf: true }, Stepper: { tag: 'input', props: range, leaf: true },
  SegmentedControl: { tag: 'div', props: choice, children: ['Segment'], styles: ['rounded', 'plain'] },
  Segment: { tag: 'button', props: { ...choice, ...navigates }, parent: ['SegmentedControl'] },
  Picker: { tag: 'select', props: value, children: ['Option'], styles: ['menu'] },
  PopUpButton: { tag: 'select', props: value, children: ['Option'], styles: ['menu'] },
  Option: { tag: 'option', props: value, leaf: true, parent: ['Picker', 'PopUpButton'] },
  ProgressView: { tag: 'progress', props: { ...range, indeterminate: 'boolean' }, leaf: true, styles: ['linear', 'circular'] },
  List: { tag: 'div', props: choice, children: ['ListRow'], styles: ['inset', 'sidebar', 'plain'] },
  ListRow: { tag: 'div', props: { ...choice, ...navigates }, parent: ['List'] },
  Table: { tag: 'table', props: choice, children: ['TableRow'], styles: ['inset', 'plain'] },
  TableRow: { tag: 'tr', props: { ...choice, ...navigates }, parent: ['Table'], children: ['TableCell', 'TableHeader'] },
  TableCell: { tag: 'td', parent: ['TableRow'] }, TableHeader: { tag: 'th', parent: ['TableRow'] },
  Toolbar: { tag: 'div', styles: ['unified', 'plain'] }, Sidebar: { tag: 'aside' }, Window: { tag: 'section' },
  Sheet: { tag: 'section', props: { open: 'boolean', dismissible: 'boolean' } },
  Popover: { tag: 'section', props: { open: 'boolean', dismissible: 'boolean', edge: ['top', 'bottom', 'leading', 'trailing'] } },
  DisclosureGroup: { tag: 'details', props: { expanded: 'boolean' } }, Summary: { tag: 'summary', parent: ['DisclosureGroup'] },
  // Explicit escape hatch: markup in a script-less, network-less sandboxed frame. See project/html.ts.
  ManagedHTML: { tag: 'iframe', props: { html: 'html', mode: ['fragment', 'document'] }, leaf: true },
  ScrollView: { tag: 'div', props: { axes: ['vertical', 'horizontal', 'both'] } }, Divider: { tag: 'hr', leaf: true }, Spacer: { tag: 'div', leaf: true },
};
export const aliases: Record<string, string> = {
  NSButton: 'Button', NSTextField: 'TextField', NSSearchField: 'SearchField', NSSecureTextField: 'SecureField', NSTextView: 'TextEditor',
  NSCheckbox: 'Checkbox', NSRadioButton: 'RadioButton', NSSwitch: 'Toggle', NSSlider: 'Slider', NSStepper: 'Stepper',
  NSSegmentedControl: 'SegmentedControl', NSPopUpButton: 'PopUpButton', NSProgressIndicator: 'ProgressView',
  NSOutlineView: 'List', NSTableView: 'Table', NSToolbar: 'Toolbar', NSSplitView: 'HStack', NSWindow: 'Window',
  NSSheet: 'Sheet', NSPopover: 'Popover', NSStackView: 'VStack', NSScrollView: 'ScrollView', NSBox: 'GroupBox',
};
const common: Record<string, Rule> = {
  text: 'string', title: 'string', label: 'string', accessibilityLabel: 'string', help: 'string',
  width: 'length', height: 'length', gap: 'length', padding: 'length', minWidth: 'length', minHeight: 'length',
  alignment: ['leading', 'center', 'trailing', 'stretch'], distribution: ['start', 'center', 'end', 'spaceBetween'],
  appearance: ['light', 'dark', 'system'], osProfile: PROFILE_IDS, controlSize: ['mini', 'small', 'regular', 'large'], accent: 'color',
  enabled: 'boolean', disabled: 'boolean', focused: 'boolean', pressed: 'boolean', windowActive: 'boolean', reducedMotion: 'boolean', reducedTransparency: 'boolean',
  action: 'id', bindingId: 'id', serializerVersion: 'number', captureValue: 'boolean', private: 'boolean', valueReset: 'value', resourceRefs: 'resources', nodeRefs: 'nodes',
};
export function canonicalType(type: string): string { return Object.hasOwn(aliases, type) ? aliases[type] : type; }
export function validateKitNode(node: PreviewNode): Recipe {
  const type = canonicalType(node.type);
  if (!Object.hasOwn(catalog, type)) throw new Error(`unsupported_component: ${node.type} (${node.id})`);
  const recipe = catalog[type];
  for (const [key, v] of Object.entries(node.props)) {
    if (key === 'style') {
      if (typeof v !== 'string' || !recipe.styles?.includes(v)) throw new Error(`unsupported_style: ${node.id}.${key}`);
      continue;
    }
    const rule = recipe.props?.[key] ?? common[key];
    if (!rule) throw new Error(`unsupported_prop: ${node.id}.${key}`);
    const valid = Array.isArray(rule) ? rule.includes(v as string)
      : rule === 'resources' ? Array.isArray(v) && v.every(r => resourceReferenceSchema.safeParse(r).success)
        : rule === 'nodes' ? Array.isArray(v) && v.every(id => typeof id === 'string' && id.length > 0)
        : rule === 'html' ? typeof v === 'string' && new TextEncoder().encode(v).length <= MAX_HTML_BYTES
        : rule === 'value' ? ['string', 'number', 'boolean'].includes(typeof v)
        : rule === 'length' ? typeof v === 'number' && Number.isFinite(v) && v >= 0 && v <= 10000
          : rule === 'number' ? typeof v === 'number' && Number.isFinite(v)
            : rule === 'color' ? typeof v === 'string' && /^#[0-9a-fA-F]{6}$/.test(v)
              : rule === 'id' ? typeof v === 'string' && /^[\w.:/-]{1,256}$/.test(v)
                : typeof v === rule;
    // Preserve the old late-conversion diagnostic while refusing all non-primitive strings,
    // including objects whose conversion happens to work. Never coerce authored objects.
    if (!valid) throw new Error(`invalid_prop: ${node.id}.${key}${typeof v === 'object' ? '; Cannot convert object to primitive value' : ''}`);
  }
  if (node.props.maxLength !== undefined && !Number.isInteger(node.props.maxLength)) throw new Error(`invalid_prop: ${node.id}.maxLength`);
  if (type === 'NavigationSplitView' && node.children.length > 3) throw new Error(`invalid_children: ${node.id}; at most three authored panes`);
  if (recipe.leaf && node.children.length) throw new Error(`invalid_children: ${node.id}`);
  if (node.props.serializerVersion !== undefined && (!Number.isInteger(node.props.serializerVersion) || Number(node.props.serializerVersion) < 1)) throw new Error(`invalid_prop: ${node.id}.serializerVersion`);
  if (['Slider', 'Stepper', 'ProgressView'].includes(type)) {
    const min = Number(node.props.min ?? 0), max = Number(node.props.max ?? 1);
    if (min >= max || !Number.isFinite(max - min) || Number(node.props.step ?? 0.1) <= 0 || (node.props.value !== undefined && (typeof node.props.value !== 'number' || node.props.value < min || node.props.value > max))) throw new Error(`invalid_prop: ${node.id}.range`);
  }
  if (['TextField', 'SearchField', 'SecureField', 'TextEditor'].includes(type)) {
    for (const key of ['value', 'defaultValue']) if (node.props[key] !== undefined && typeof node.props[key] !== 'string') throw new Error(`invalid_prop: ${node.id}.${key}; Cannot convert object to primitive value`);
  }
  return recipe;
}
// JSON-only metadata can be pinned independently of executable renderer bytes.
export function catalogMetadata(): Json { return JSON.parse(JSON.stringify({ version: KIT_VERSION, aliases, catalog, common })); }
