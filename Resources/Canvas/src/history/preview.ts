import { z } from 'zod';
import type { DOMRenderer } from '../renderer/dom.ts';

const finite = z.number().finite();
export const selectionSchema = z.strictObject({ kind: z.literal('selection.changed'), nodeId: z.string().min(1).max(1024),
  subjectRevision: z.string().min(1).max(1024), bounds: z.strictObject({ x: finite, y: finite, width: finite.nonnegative(), height: finite.nonnegative() }) });
export type ElementSelection = z.infer<typeof selectionSchema>;

// One identity/geometry channel for history and later annotations. Rectangles are
// frame-local CSS pixels: scrolling/zoom are already in getBoundingClientRect;
// a consumer adds the iframe offset once and never multiplies by devicePixelRatio.
export class ElementChannel {
  selecting = false;
  private selected: string | null = null;
  private overlay = document.createElement('div');
  constructor(private renderer: DOMRenderer, private send: (selection: ElementSelection) => void) {
    this.overlay.setAttribute('aria-hidden', 'true');
    Object.assign(this.overlay.style, { position: 'fixed', pointerEvents: 'none', border: '2px solid #007aff', boxSizing: 'border-box', zIndex: '2147483647', display: 'none' });
    document.body.append(this.overlay);
    const pick = (event: Event) => {
      if (!this.selecting || !(event.target instanceof Element)) return;
      const target = event.target.closest<HTMLElement>('[data-node-id]');
      if (!target || this.renderer.resolveElement(target.dataset.nodeId!) !== target) return;
      event.preventDefault(); event.stopImmediatePropagation();
      if (event.type === 'click') this.highlight(target.dataset.nodeId!, true);
    };
    document.addEventListener('pointerdown', pick, true); document.addEventListener('click', pick, true);
    document.addEventListener('scroll', () => this.paint(), true); window.addEventListener('resize', () => this.paint());
  }
  highlight(nodeId: string | null, notify = false) {
    this.selected = nodeId; const selection = this.paint();
    if (notify && selection) this.send(selection);
    return selection;
  }
  paint(): ElementSelection | null {
    const element = this.selected ? this.renderer.resolveElement(this.selected) : undefined;
    if (!element || !this.renderer.appliedRevision || !element.getClientRects().length) { this.overlay.style.display = 'none'; return null; }
    const { x, y, width, height } = element.getBoundingClientRect();
    Object.assign(this.overlay.style, { display: 'block', left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
    return { kind: 'selection.changed', nodeId: this.selected!, subjectRevision: this.renderer.appliedRevision, bounds: { x, y, width, height } };
  }
}
