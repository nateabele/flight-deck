import { createDocument } from '../../src/engine/model.ts';
import type { DocumentState, Json } from '../../src/engine/protocol.ts';
export function kitFixture(): DocumentState {
  const s = createDocument('gallery');
  const add = (id: string, type: string, props: Record<string, Json> = {}, parent = 'root') => {
    s.nodes[id] = { id, type, props, children: [] }; s.nodes[parent].children.push(id);
  };
  s.nodes.root.props = { appearance: 'light', osProfile: 'macOS-15-v1', accent: '#007aff', padding: 20, gap: 12 };
  add('window', 'Window', { title: 'Canvas Controls' });
  add('toolbar', 'Toolbar', {}, 'window');
  add('save', 'NSButton', { title: 'Save', role: 'default', action: 'save' }, 'toolbar');
  add('body', 'HStack', {}, 'window'); add('sidebar', 'Sidebar', { width: 160 }, 'body');
  add('list', 'List', { value: 'general' }, 'sidebar');
  for (const value of ['general', 'advanced']) add(`row-${value}`, 'ListRow', { text: value, value }, 'list');
  add('form', 'Form', {}, 'body');
  for (const type of ['TextField', 'SearchField', 'SecureField', 'TextEditor', 'Checkbox', 'Toggle', 'Slider', 'Stepper', 'ProgressView']) {
    add(type, type, { accessibilityLabel: type, ...(type === 'Slider' || type === 'Stepper' || type === 'ProgressView' ? { value: 0.5, min: 0, max: 1, step: 0.1 } : {}) }, 'form');
  }
  add('radios', 'RadioGroup', { value: 'one', bindingId: 'radio-value' }, 'form');
  for (const value of ['one', 'two']) add(`radio-${value}`, 'RadioButton', { title: value, value }, 'radios');
  add('segments', 'SegmentedControl', { value: 'one' }, 'form');
  for (const value of ['one', 'two']) add(`segment-${value}`, 'Segment', { title: value, value }, 'segments');
  add('popup', 'PopUpButton', { value: 'one' }, 'form');
  for (const value of ['one', 'two']) add(`option-${value}`, 'Option', { text: value, value }, 'popup');
  add('table', 'Table', {}, 'form'); add('table-head', 'TableRow', {}, 'table');
  add('header-name', 'TableHeader', { text: 'Name' }, 'table-head'); add('header-status', 'TableHeader', { text: 'Status' }, 'table-head');
  add('table-row', 'TableRow', { value: 'a' }, 'table');
  add('cell-name', 'TableCell', { text: 'Engine' }, 'table-row'); add('cell-status', 'TableCell', { text: 'Ready' }, 'table-row');
  add('sheet', 'Sheet', { title: 'Sheet', open: true }, 'form'); add('sheet-text', 'Text', { text: 'Review changes' }, 'sheet');
  add('popover', 'Popover', { title: 'Details', open: true }, 'form'); add('popover-text', 'Text', { text: 'Local information' }, 'popover');
  add('footer', 'HStack', {}, 'window'); add('caption', 'Text', { text: 'Private edits stay local', style: 'caption' }, 'footer'); add('spacer', 'Spacer', {}, 'footer');
  return s;
}
