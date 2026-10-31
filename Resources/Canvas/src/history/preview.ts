import { z } from 'zod';
import type { DOMRenderer } from '../renderer/dom.ts';

const finite = z.number().finite();
export const selectionSchema = z.strictObject({ kind: z.literal('selection.changed'), nodeId: z.string().min(1).max(1024),
  subjectRevision: z.string().min(1).max(1024), bounds: z.strictObject({ x: finite, y: finite, width: finite.nonnegative(), height: finite.nonnegative() }) });
export const appliedRevisionSchema = z.strictObject({ kind: z.literal('preview.applied'), revision: z.string().min(1).max(1024).nullable() });
export type ElementSelection = z.infer<typeof selectionSchema>;

// Clip in the element's own viewport CSS space before crossing a frame boundary.
// Overflow ancestors clip their client box, not the border or a screen-pixel box.
export function visibleElementBounds(element: HTMLElement): ElementSelection['bounds'] | null {
  const view = element.ownerDocument.defaultView!;
  const rect = element.getBoundingClientRect();
  let left = Math.max(0, rect.left), top = Math.max(0, rect.top), right = Math.min(view.innerWidth, rect.right), bottom = Math.min(view.innerHeight, rect.bottom);
  for (let parent = element.parentElement; parent; parent = parent.parentElement) {
    const style = view.getComputedStyle(parent), clipX = /^(hidden|clip|scroll|auto)$/.test(style.overflowX), clipY = /^(hidden|clip|scroll|auto)$/.test(style.overflowY);
    if (!clipX && !clipY) continue;
    const r = parent.getBoundingClientRect(), sx = r.width / parent.offsetWidth, sy = r.height / parent.offsetHeight;
    if (![sx, sy].every(n => Number.isFinite(n) && n > 0)) return null;
    const x = r.x + parent.clientLeft * sx, y = r.y + parent.clientTop * sy;
    if (clipX) { left = Math.max(left, x); right = Math.min(right, x + parent.clientWidth * sx); }
    if (clipY) { top = Math.max(top, y); bottom = Math.min(bottom, y + parent.clientHeight * sy); }
  }
  return right > left && bottom > top ? { x: left, y: top, width: right - left, height: bottom - top } : null;
}
// One identity/geometry channel for history and annotations. Rectangles are
// frame-local CSS pixels: scrolling/zoom are already in getBoundingClientRect;
// a consumer adds the iframe offset once and never multiplies by devicePixelRatio.
export class ElementChannel {
  selecting = false;
  private selected: string | null = null;
  private overlay = document.createElement('div');
  private renderer: DOMRenderer;
  private send: (selection: ElementSelection | null, picked: boolean) => void;
  constructor(renderer: DOMRenderer, send: (selection: ElementSelection | null, picked: boolean) => void) {
    this.renderer = renderer; this.send = send;
    this.overlay.setAttribute('aria-hidden', 'true');
    Object.assign(this.overlay.style, { position: 'fixed', pointerEvents: 'none', border: '2px solid #007aff', boxSizing: 'border-box', zIndex: '2147483647', display: 'none' });
    document.body.append(this.overlay);
    const pick = (event: Event) => {
      if (!this.selecting || !(event.target instanceof Element)) return;
      const target = event.target.closest<HTMLElement>('[data-node-id]');
      if (!target || this.renderer.resolveElement(target.dataset.nodeId!) !== target) return;
      event.preventDefault(); event.stopImmediatePropagation();
      if (event.type === 'click' || event.type === 'keydown') this.highlight(target.dataset.nodeId!, true);
    };
    document.addEventListener('pointerdown', pick, true); document.addEventListener('click', pick, true);
    const key = (event: KeyboardEvent) => { if (['Enter', ' ', 'ArrowUp', 'ArrowDown', 'ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(event.key)) pick(event); };
    document.addEventListener('keydown', key, true); document.addEventListener('keyup', key, true);
    const update = () => this.refresh();
    document.addEventListener('scroll', update, true); window.addEventListener('resize', update);
  }
  highlight(nodeId: string | null, notify = false) {
    this.selected = nodeId; const selection = this.paint();
    if (notify && selection) this.send(selection, true);
    return selection;
  }
  refresh() { const selection = this.paint(); if (this.selected) this.send(selection, false); }
  paint(): ElementSelection | null {
    const element = this.selected ? this.renderer.resolveElement(this.selected) : undefined;
    if (!element || !this.renderer.appliedRevision || !element.getClientRects().length) { this.overlay.style.display = 'none'; return null; }
    const bounds = visibleElementBounds(element);
    if (!bounds) { this.overlay.style.display = 'none'; return null; }
    const { x, y, width, height } = bounds;
    Object.assign(this.overlay.style, { display: 'block', left: `${x}px`, top: `${y}px`, width: `${width}px`, height: `${height}px` });
    return { kind: 'selection.changed', nodeId: this.selected!, subjectRevision: this.renderer.appliedRevision, bounds: { x, y, width, height } };
  }
}
