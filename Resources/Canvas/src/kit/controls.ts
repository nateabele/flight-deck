import type { PreviewNode } from '../engine/protocol.ts';
import type { Environment } from './layout.ts';
import { layoutStyles } from './layout.ts';
import { constraintsFor, normalizedValue } from './constraints.ts';
import { catalog } from './catalog.ts';
import { analyzeHtml, managedSrcdoc } from '../project/html.ts';
export function prepareControl(node: PreviewNode, type: string, env: Environment) {
  const p = node.props, tag = catalog[type].tag;
  const constraints = constraintsFor(node, type);
  const inputType = tag === 'input' ? ({ SearchField: 'search', SecureField: 'password', Checkbox: 'checkbox', Toggle: 'checkbox', Slider: 'range', Stepper: 'number' } as Record<string, string>)[type] ?? String(p.inputType ?? 'text') : null;
  const attributes: Record<string, string> = { 'data-kit-type': type, 'data-kit-size': env.controlSize, 'data-kit-profile': env.osProfile, 'data-kit-style': String(p.style ?? ''), 'aria-disabled': String(env.disabled) };
  for (const [prop, attr] of Object.entries({ appearance: 'data-kit-appearance', windowActive: 'data-kit-active', reducedMotion: 'data-kit-reduced-motion', reducedTransparency: 'data-kit-reduced-transparency', focused: 'data-kit-focused', pressed: 'data-kit-pressed', edge: 'data-kit-edge', axes: 'data-kit-axes', columnVisibility: 'data-kit-columns' })) if (p[prop] !== undefined) attributes[attr] = String(p[prop]);
  const label = p.accessibilityLabel ?? p.title ?? p.label ?? p.text;
  if (label !== undefined) attributes['aria-label'] = String(label);
  if (type === 'Button') attributes['data-kit-role'] = String(p.role ?? 'normal');
  if (typeof p.navigate === 'string') attributes['data-kit-navigate'] = p.navigate;
  if (p.help !== undefined) attributes.title = String(p.help);
  const roles: Record<string, string> = { RadioGroup: 'radiogroup', RadioButton: 'radio', SegmentedControl: 'radiogroup', Segment: 'radio', List: 'listbox', ListRow: 'option', Toolbar: 'toolbar', Sheet: 'dialog', Popover: 'dialog' };
  if (roles[type]) attributes.role = roles[type];
  if (['Segment', 'RadioButton'].includes(type)) attributes['aria-checked'] = String(p.selected === true);
  if (['ListRow', 'TableRow'].includes(type)) attributes['aria-selected'] = String(p.selected === true);
  if (['Sheet', 'Popover', 'ListRow', 'TableRow', 'RadioButton', 'Segment'].includes(type)) attributes.tabindex = env.disabled ? '-1' : '0';
  if (type === 'Toggle' && p.style !== 'checkbox') attributes.role = 'switch';
  if (type === 'Label' && p.forId) attributes.for = `canvas-node-${p.forId}`;
  if (type === 'TableHeader') attributes.scope = 'col';
  if (['Segment', 'RadioButton', 'ListRow', 'TableRow'].includes(type)) attributes['data-kit-option'] = String(p.value ?? node.id);
  if (['Slider', 'Stepper'].includes(type)) {
    attributes.min = String(p.min ?? 0); attributes.max = String(p.max ?? 1); attributes.step = String(p.step ?? 0.1);
  }
  if (p.maxLength !== undefined) attributes.maxlength = String(p.maxLength);
  const textAllowed = !['input', 'textarea', 'select', 'progress', 'hr', 'iframe'].includes(tag);
  const styles: Record<string, string> = layoutStyles(node, type, env);
  let progress: { max: number; value: number | null; } | null = null;
  if (type === 'ProgressView') {
    const min = Number(p.min ?? 0), max = Number(p.max ?? 1) - min, value = Number(p.value ?? min) - min;
    const ratio = value / max;
    if (!Number.isFinite(max) || !Number.isFinite(value) || !Number.isFinite(ratio)) throw new Error(`invalid_prop: ${node.id}.derivedProgress`);
    progress = { max, value: p.indeterminate === true ? null : value };
    styles['--kit-progress-ratio'] = String(ratio);
  }
  // Managed HTML never gets a script permission: the frame is sandboxed with no allow-* token.
  let managed: { srcdoc: string; mode: 'fragment' | 'document'; } | null = null;
  if (type === 'ManagedHTML') {
    const html = String(p.html ?? ''), analysis = analyzeHtml(html), mode = (p.mode ?? analysis.mode) as 'fragment' | 'document';
    managed = { srcdoc: managedSrcdoc(html, mode), mode };
    Object.assign(attributes, { sandbox: '', referrerpolicy: 'no-referrer', 'data-managed-mode': mode, 'data-managed-scripts': analysis.blockedBy.length ? 'blocked' : 'none' });
    if (p.title !== undefined) attributes.title = String(p.title);
  }
  return {
    className: `kit-node kit-${type} ${catalog[type].upstream ?? ''}`,
    styles, attributes, constraints,
    text: textAllowed && !node.children.length ? String(p.text ?? p.title ?? p.label ?? '') : null,
    disabled: env.disabled, input: inputType === null ? null : { type: inputType, defaultValue: String(p.defaultValue ?? ''), checked: (p.checked ?? p.defaultChecked) === true },
    field: tag === 'input' || tag === 'textarea' ? { value: normalizedValue(String(p.value ?? p.defaultValue ?? (constraints.kind === 'number' ? constraints.min : '')), constraints), placeholder: String(p.placeholder ?? ''), readOnly: p.readOnly === true } : null,
    optionValue: tag === 'option' ? String(p.value ?? p.text ?? '') : null,
    selection: ['select', 'div', 'table'].includes(tag) && (p.value ?? p.defaultValue) !== undefined ? String(p.value ?? p.defaultValue) : null,
    expanded: p.expanded === true, open: p.open !== false,
    progress, managed,
  };
}
