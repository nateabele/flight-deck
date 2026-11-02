import { visibleElementBounds } from '../history/preview.ts';
import type { ElementSelection } from '../history/preview.ts';
export type Bounds = ElementSelection['bounds'];
export type FrameGeometry = { rect: Bounds; layoutWidth: number; layoutHeight: number; borderLeft: number; borderTop: number; viewportWidth: number; viewportHeight: number; clips: Bounds[] };
function intersect(a: Bounds, b: Bounds): Bounds | null {
  const x = Math.max(a.x, b.x), y = Math.max(a.y, b.y), right = Math.min(a.x + a.width, b.x + b.width), bottom = Math.min(a.y + a.height, b.y + b.height);
  return right > x && bottom > y ? { x, y, width: right - x, height: bottom - y } : null;
}
// Both inputs and result are viewport CSS pixels. rect/layout includes parent CSS
// zoom/scale; the child's DOMRect already includes child scroll/zoom. DPR is irrelevant.
export function mapFrameBounds(bounds: Bounds, frame: FrameGeometry): Bounds | null {
  const sx = frame.rect.width / frame.layoutWidth, sy = frame.rect.height / frame.layoutHeight;
  if (![sx, sy].every(v => Number.isFinite(v) && v > 0)) return null;
  const content = { x: frame.rect.x + frame.borderLeft * sx, y: frame.rect.y + frame.borderTop * sy, width: frame.viewportWidth * sx, height: frame.viewportHeight * sy };
  let mapped: Bounds | null = { x: content.x + bounds.x * sx, y: content.y + bounds.y * sy, width: bounds.width * sx, height: bounds.height * sy };
  for (const clip of [content, ...frame.clips]) { if (!mapped) break; mapped = intersect(mapped, clip); }
  return mapped;
}
export class AnnotationOverlay {
  private marker = document.createElement('div');
  private selection: ElementSelection | null = null;
  private frame: HTMLIFrameElement;
  constructor(frame: HTMLIFrameElement) {
    this.frame = frame;
    this.marker.id = 'annotation-anchor'; this.marker.setAttribute('aria-hidden', 'true');
    this.marker.style.cssText = 'position:fixed;pointer-events:none;border:2px solid Highlight;box-sizing:border-box;z-index:100;display:none'; document.body.append(this.marker);
    window.addEventListener('scroll', () => this.paint(), true); window.addEventListener('resize', () => this.paint());
    new ResizeObserver(() => this.paint()).observe(frame);
  }
  update(selection: ElementSelection | null) { this.selection = selection; this.paint(); }
  paint() {
    const rect = this.frame.getBoundingClientRect(), visible = visibleElementBounds(this.frame);
    const clips = visible ? [visible] : [];
    const b = visible && this.selection && mapFrameBounds(this.selection.bounds, { rect, layoutWidth: this.frame.offsetWidth, layoutHeight: this.frame.offsetHeight,
      borderLeft: this.frame.clientLeft, borderTop: this.frame.clientTop, viewportWidth: this.frame.clientWidth, viewportHeight: this.frame.clientHeight, clips });
    this.marker.style.display = b ? 'block' : 'none';
    if (b) Object.assign(this.marker.style, { left: `${b.x}px`, top: `${b.y}px`, width: `${b.width}px`, height: `${b.height}px` });
  }
}
