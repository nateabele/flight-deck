import type { CompactNode, CompactRecord } from '../src/stream/compact.ts';
// The three equal-output workloads and ten repeated edits registered in benchmark-protocol.md.
// Each edit is stated once, as a compact record; the verbose engine command and the legacy
// HTML patch are both derived from the same intent, so every method makes the same change.
export type Workload = { name: string; description: string; tree: CompactNode; edits: { name: string; record: CompactRecord }[]; project?: boolean };
const row = (id: string, a: string, b: string): CompactNode => ({ id, type: 'TableRow', kids: [{ id: `${id}-a`, type: 'TableCell', props: { text: a } }, { id: `${id}-b`, type: 'TableCell', props: { text: b } }] });
const check = (id: string, label: string, type: 'Checkbox' | 'Toggle', checked = true): CompactNode => ({ id: `${id}-row`, type: 'HStack', props: { gap: 8, alignment: 'center' }, kids: [{ id, type, props: { checked } }, { id: `${id}-label`, type: 'Text', props: { text: label } }] });
export const desktop: Workload = {
  name: 'desktop-settings', description: 'Sidebar, pane title, search, account field, default Save, checkbox, switch, segmented control, slider, 4-row table, toolbar, status text.',
  tree: { id: 'win', type: 'Window', props: { width: 760, appearance: 'light' }, kids: [
    { id: 'toolbar', type: 'Toolbar', kids: [{ id: 'search', type: 'SearchField', props: { placeholder: 'Search' } }] },
    { id: 'body', type: 'HStack', props: { gap: 0, alignment: 'stretch' }, kids: [
      { id: 'sidebar', type: 'Sidebar', props: { width: 200, gap: 8, padding: 12 }, kids: [
        { id: 'sec-general', type: 'Text', props: { text: 'General', style: 'headline' } }, { id: 'sec-accounts', type: 'Text', props: { text: 'Accounts', style: 'headline' } }, { id: 'sec-privacy', type: 'Text', props: { text: 'Privacy', style: 'headline' } }] },
      { id: 'pane', type: 'VStack', props: { gap: 12, padding: 16 }, kids: [
        { id: 'title', type: 'Text', props: { text: 'Accounts', style: 'title' } },
        { id: 'account', type: 'HStack', props: { gap: 8, alignment: 'center' }, kids: [{ id: 'account-label', type: 'Label', props: { text: 'Account', forId: 'account-field' } }, { id: 'account-field', type: 'TextField', props: { placeholder: 'name@example.com', defaultValue: '' } }] },
        { id: 'save', type: 'Button', props: { title: 'Save', role: 'default' } },
        check('sync', 'Sync mail', 'Checkbox'), check('notify', 'Notifications', 'Toggle'),
        { id: 'view', type: 'SegmentedControl', props: { value: 'a' }, kids: [{ id: 'view-a', type: 'Segment', props: { text: 'Day', value: 'a', selected: true } }, { id: 'view-b', type: 'Segment', props: { text: 'Week', value: 'b' } }, { id: 'view-c', type: 'Segment', props: { text: 'Month', value: 'c' } }] },
        { id: 'volume', type: 'Slider', props: { min: 0, max: 100, step: 1, value: 40 } },
        { id: 'table', type: 'Table', kids: [row('r1', 'Inbox', '12'), row('r2', 'Sent', '3'), row('r3', 'Drafts', '1'), row('r4', 'Archive', '204')] },
        { id: 'status', type: 'Text', props: { text: 'Last synced 2 minutes ago', style: 'caption' } }] }] }] },
  edits: [
    { name: 'section width and spacing', record: { id: 'e1', ops: [{ op: 'set', id: 'sidebar', props: { width: 240, gap: 12 } }] } },
    { name: 'replace title', record: { id: 'e2', ops: [{ op: 'set', id: 'title', props: { text: 'Account settings' } }] } },
    { name: 'edit button label', record: { id: 'e3', ops: [{ op: 'set', id: 'save', props: { title: 'Save changes' } }] } },
    { name: 'change button role', record: { id: 'e4', ops: [{ op: 'set', id: 'save', props: { role: 'destructive' } }] } },
    { name: 'toggle disabled state', record: { id: 'e5', ops: [{ op: 'set', id: 'notify', props: { disabled: true } }] } },
    { name: 'change one table cell', record: { id: 'e6', ops: [{ op: 'set', id: 'r2-b', props: { text: '7' } }] } },
    { name: 'insert row', record: { id: 'e7', ops: [{ op: 'add', to: 'table', id: 'r5', type: 'TableRow', kids: [{ id: 'r5-a', type: 'TableCell', props: { text: 'Trash' } }, { id: 'r5-b', type: 'TableCell', props: { text: '0' } }] }] } },
    { name: 'move row', record: { id: 'e8', ops: [{ op: 'move', id: 'r3', to: 'table', before: 'r1' }] } },
    { name: 'remove row', record: { id: 'e9', ops: [{ op: 'del', id: 'r2' }] } },
    { name: 'change authored field default', record: { id: 'e10', ops: [{ op: 'set', id: 'account-field', props: { defaultValue: 'me@example.com' } }] } },
  ],
};
export const dashboard: Workload = {
  name: 'project-web-dashboard', project: true, description: 'Navigation, 3 metric cards, search, filter, 4-row table and an action button, reusing the discovered project accent token.',
  tree: { id: 'app', type: 'HStack', props: { gap: 0, alignment: 'stretch', accent: '#ff375f' }, kids: [
    { id: 'nav', type: 'VStack', props: { width: 180, gap: 6, padding: 12 }, kids: ['Overview', 'Reports', 'Settings'].map(n => ({ id: `nav-${n.toLowerCase()}`, type: 'Button', props: { title: n, style: 'borderless' } })) },
    { id: 'main', type: 'VStack', props: { gap: 12, padding: 16 }, kids: [
      { id: 'cards', type: 'HStack', props: { gap: 12 }, kids: [['revenue', 'Revenue', '$12.4k'], ['users', 'Users', '1,204'], ['churn', 'Churn', '2.1%']].map(([id, title, value]) => ({ id: `card-${id}`, type: 'GroupBox', props: { title }, kids: [{ id: `card-${id}-value`, type: 'Text', props: { text: value, style: 'title' } }] })) },
      { id: 'filters', type: 'HStack', props: { gap: 8 }, kids: [{ id: 'search', type: 'SearchField', props: { placeholder: 'Search orders' } },
        { id: 'filter', type: 'Picker', props: { value: 'all' }, kids: [{ id: 'f-all', type: 'Option', props: { text: 'All', value: 'all' } }, { id: 'f-open', type: 'Option', props: { text: 'Open', value: 'open' } }] },
        { id: 'new', type: 'Button', props: { title: 'New order', role: 'default' } }] },
      { id: 'table', type: 'Table', kids: [row('r1', 'A-1001', 'Paid'), row('r2', 'A-1002', 'Open'), row('r3', 'A-1003', 'Paid'), row('r4', 'A-1004', 'Refunded')] }] }] },
  edits: [
    { name: 'section width and spacing', record: { id: 'e1', ops: [{ op: 'set', id: 'nav', props: { width: 220, gap: 10 } }] } },
    { name: 'replace title', record: { id: 'e2', ops: [{ op: 'set', id: 'card-revenue', props: { title: 'Net revenue' } }] } },
    { name: 'edit button label', record: { id: 'e3', ops: [{ op: 'set', id: 'new', props: { title: 'Create order' } }] } },
    { name: 'change button role', record: { id: 'e4', ops: [{ op: 'set', id: 'new', props: { role: 'normal' } }] } },
    { name: 'toggle disabled state', record: { id: 'e5', ops: [{ op: 'set', id: 'filter', props: { disabled: true } }] } },
    { name: 'change one table cell', record: { id: 'e6', ops: [{ op: 'set', id: 'r2-b', props: { text: 'Paid' } }] } },
    { name: 'insert row', record: { id: 'e7', ops: [{ op: 'add', to: 'table', id: 'r5', type: 'TableRow', kids: [{ id: 'r5-a', type: 'TableCell', props: { text: 'A-1005' } }, { id: 'r5-b', type: 'TableCell', props: { text: 'Open' } }] }] } },
    { name: 'move row', record: { id: 'e8', ops: [{ op: 'move', id: 'r4', to: 'table', before: 'r1' }] } },
    { name: 'remove row', record: { id: 'e9', ops: [{ op: 'del', id: 'r3' }] } },
    { name: 'change authored field default', record: { id: 'e10', ops: [{ op: 'set', id: 'search', props: { defaultValue: 'A-10' } }] } },
  ],
};
const listRow = (id: string, text: string): CompactNode => ({ id, type: 'ListRow', kids: [{ id: `${id}-t`, type: 'Text', props: { text } }] });
export const mobile: Workload = {
  name: 'mobile-settings', description: 'Navigation title, two grouped sections, text field, switch, segmented control, progress and action button at a 390-point viewport (HTML representation, not native execution).',
  tree: { id: 'phone', type: 'VStack', props: { width: 390, gap: 12, padding: 16 }, kids: [
    { id: 'nav-title', type: 'Text', props: { text: 'Settings', style: 'title' } },
    { id: 'profile', type: 'Form', props: { gap: 8 }, kids: [{ id: 'name', type: 'TextField', props: { placeholder: 'Full name', defaultValue: '' } }, check('airplane', 'Airplane mode', 'Toggle', false)] },
    { id: 'display', type: 'Form', props: { gap: 8 }, kids: [{ id: 'size', type: 'SegmentedControl', props: { value: 'm' }, kids: [{ id: 'size-s', type: 'Segment', props: { text: 'S', value: 's' } }, { id: 'size-m', type: 'Segment', props: { text: 'M', value: 'm', selected: true } }, { id: 'size-l', type: 'Segment', props: { text: 'L', value: 'l' } }] },
      { id: 'storage', type: 'ProgressView', props: { min: 0, max: 100, value: 64 } }] },
    { id: 'list', type: 'List', kids: [listRow('l1', 'Wi-Fi'), listRow('l2', 'Bluetooth'), listRow('l3', 'Cellular'), listRow('l4', 'Battery')] },
    { id: 'apply', type: 'Button', props: { title: 'Apply', role: 'default' } }] },
  edits: [
    { name: 'section width and spacing', record: { id: 'e1', ops: [{ op: 'set', id: 'profile', props: { gap: 14, padding: 8 } }] } },
    { name: 'replace title', record: { id: 'e2', ops: [{ op: 'set', id: 'nav-title', props: { text: 'Preferences' } }] } },
    { name: 'edit button label', record: { id: 'e3', ops: [{ op: 'set', id: 'apply', props: { title: 'Apply changes' } }] } },
    { name: 'change button role', record: { id: 'e4', ops: [{ op: 'set', id: 'apply', props: { role: 'destructive' } }] } },
    { name: 'toggle disabled state', record: { id: 'e5', ops: [{ op: 'set', id: 'airplane', props: { disabled: true } }] } },
    { name: 'change one list cell', record: { id: 'e6', ops: [{ op: 'set', id: 'l2-t', props: { text: 'Bluetooth (on)' } }] } },
    { name: 'insert row', record: { id: 'e7', ops: [{ op: 'add', to: 'list', id: 'l5', type: 'ListRow', kids: [{ id: 'l5-t', type: 'Text', props: { text: 'Hotspot' } }] }] } },
    { name: 'move row', record: { id: 'e8', ops: [{ op: 'move', id: 'l4', to: 'list', before: 'l1' }] } },
    { name: 'remove row', record: { id: 'e9', ops: [{ op: 'del', id: 'l3' }] } },
    { name: 'change authored field default', record: { id: 'e10', ops: [{ op: 'set', id: 'name', props: { defaultValue: 'Ada Lovelace' } }] } },
  ],
};
export const workloads = [desktop, dashboard, mobile];
