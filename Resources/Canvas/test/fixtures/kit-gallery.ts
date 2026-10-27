import { DOMRenderer } from '../../src/renderer/dom.ts';
import { createDocument } from '../../src/engine/model.ts';
import { kitFixture } from './kit.ts';
import { profiles } from '../../src/kit/profiles.ts';
import type { Json } from '../../src/engine/protocol.ts';
const renderer = new DOMRenderer(document.querySelector('main')!);
const controls = ['Button', 'Checkbox', 'TextField', 'SearchField', 'SecureField', 'PopUpButton', 'SegmentedControl', 'Slider', 'Stepper', 'Toggle'] as const;
function scene(profile: keyof typeof profiles, appearance: string, state: string) {
  const s = createDocument('native-reference');
  const add = (id: string, type: string, props: Record<string, Json>, parent = 'root') => { s.nodes[id] = { id, type, props, children: [] }; s.nodes[parent].children.push(id); };
  s.nodes.root.props = { osProfile: profile, appearance, windowActive: state !== 'inactive', reducedMotion: true, reducedTransparency: true, width: 960, height: 720, padding: 16, gap: 0 };
  controls.forEach((type, index) => {
    add(`row-${index}`, 'HStack', { height: 64, gap: 0 }); add(`label-${index}`, 'Text', { text: type, width: 144 }, `row-${index}`);
    for (const size of ['mini', 'small', 'regular', 'large'] as const) {
      const id = `${type}-${size}`;
      add(`slot-${id}`, 'VStack', { width: 196 }, `row-${index}`);
      const numeric = ['Slider', 'Stepper'].includes(type);
      const props: Record<string, Json> = { controlSize: size, enabled: state !== 'disabled', pressed: state === 'pressed', focused: state === 'focus', accessibilityLabel: type };
      if (type === 'Button') props.title = 'Save';
      if (['TextField', 'SearchField', 'SecureField'].includes(type)) { props.value = 'Sample'; props.width = 160; }
      if (['Checkbox', 'Toggle'].includes(type)) props.checked = state === 'selected';
      if (numeric) { props.value = 0.5; props.min = 0; props.max = 1; props.step = 0.1; }
      if (type === 'Slider') props.width = 156;
      if (type === 'Stepper') props.width = 64;
      if (['SegmentedControl', 'PopUpButton'].includes(type)) { props.value = 'One'; props.width = 160; }
      add(id, type, props, `slot-${id}`);
      if (type === 'PopUpButton') for (const value of ['One', 'Two']) add(`${id}-${value}`, 'Option', { value, text: value }, id);
      if (type === 'SegmentedControl') for (const value of ['One', 'Two', 'Three']) add(`${id}-${value}`, 'Segment', { value, title: value }, id);
    }
  });
  renderer.apply(s);
  return JSON.stringify(controls.flatMap(control => ['mini', 'small', 'regular', 'large'].map(controlSize => {
    const e = document.querySelector<HTMLElement>(`[data-node-id="${control}-${controlSize}"]`)!;
    const r = e.getBoundingClientRect(), css = getComputedStyle(e);
    return { control, controlSize, height: r.height, width: r.width, fontSize: parseFloat(css.fontSize), x: r.x, y: r.y };
  })));
}
function buttonTitles(profile: keyof typeof profiles) {
  const s=createDocument('button-titles');s.nodes.root.props={osProfile:profile,appearance:'light'};
  const rows: {id:string;title:string;controlSize:string}[]=[];
  for(const title of ['Cancel','Apply changes','OK']) for(const controlSize of ['mini','small','regular','large']) {
    const id=`button-${rows.length}`;s.nodes.root.children.push(id);
    s.nodes[id]={id,type:'Button',props:{title,controlSize},children:[]};rows.push({id,title,controlSize});
  }
  renderer.apply(s);
  return JSON.stringify(rows.map(row=>({...row,width:document.querySelector<HTMLElement>(`[data-node-id="${row.id}"]`)!.getBoundingClientRect().width})));
}
Object.assign(window, { kitGallery: { scene, buttonTitles, full() { renderer.apply(kitFixture()); }, renderer } });
(window as any).kitGallery.full();
