import { hashBytes } from '../host/storage.ts';
import { CanvasError } from '../engine/model.ts';
import type { PreviewNode } from '../engine/protocol.ts';
// Managed HTML is an explicit escape hatch: one authored node whose `html` prop is a fragment
// or a full document. The built-in renderer never runs its scripts. It shows the markup in a
// sandboxed frame with no script permission and no network (see `managedSrcdoc`), so the
// analysis below informs labels and refusals but is not what keeps preview code contained.
// Executing scripts needs an explicitly selected isolated project adapter, and a changed
// `html` prop is a reload of the frame, never a patch: script state is not preserved.
export const MAX_HTML_BYTES = 256 * 1024;
export type HtmlAnalysis = { mode: 'fragment' | 'document'; bytes: number; hash: string; scripts: number; handlers: number; scriptUrls: number; embeds: number; blockedBy: string[] };
const utf8 = new TextEncoder();
const entities: Record<string, string> = { colon: ':', tab: '', newline: '', lpar: '(', rpar: ')' };
function decodeEntities(value: string): string {
  return value.replace(/&#x([0-9a-f]+);?/gi, (_, h) => String.fromCodePoint(Math.min(parseInt(h, 16), 0x10ffff)))
    .replace(/&#(\d+);?/g, (_, d) => String.fromCodePoint(Math.min(Number(d), 0x10ffff))).replace(/&([a-z]+);/gi, (m, n) => entities[n.toLowerCase()] ?? m);
}
export function analyzeHtml(html: string): HtmlAnalysis {
  const bytes = utf8.encode(html);
  if (bytes.length > MAX_HTML_BYTES) throw new CanvasError('html_too_large', `managed HTML exceeds ${MAX_HTML_BYTES} bytes`);
  const head = html.replace(/^(?:\s|<!--[\s\S]*?-->)*/, '');
  const mode = /^<!doctype\b/i.test(head) || /^<html[\s>]/i.test(head) ? 'document' : 'fragment';
  const scripts = html.match(/<\s*script\b/gi)?.length ?? 0;
  const handlers = html.match(/[\s/"'`]on[a-z]+\s*=/gi)?.length ?? 0;
  const embeds = html.match(/<\s*(?:iframe|object|embed|applet|frame|frameset|base)\b/gi)?.length ?? 0;
  let scriptUrls = 0;
  for (const m of html.matchAll(/\b(?:href|src|action|formaction|xlink:href|data|poster)\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)/gi)) {
    const value = decodeEntities(m[1].replace(/^["']|["']$/g, '')).replace(/[\u0000- \u007f-\u009f]/g, '').toLowerCase();
    if (/^(?:javascript|vbscript):/.test(value) || value.startsWith('data:text/html')) scriptUrls++;
  }
  const blockedBy = [scripts && 'script', handlers && 'handler', scriptUrls && 'script-url', embeds && 'embed'].filter((v): v is string => typeof v === 'string');
  return { mode, bytes: bytes.length, hash: hashBytes(bytes), scripts, handlers, scriptUrls, embeds, blockedBy };
}
export function managedHtmlNode(id: string, html: string, options: { title?: string; width?: number; height?: number } = {}): PreviewNode {
  const analysis = analyzeHtml(html);
  return { id, type: 'ManagedHTML', props: { html, mode: analysis.mode, ...(options.title ? { title: options.title } : {}), ...(options.width ? { width: options.width } : {}), ...(options.height ? { height: options.height } : {}) }, children: [] };
}
const policy = "default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src data:; font-src data:; form-action 'none'; base-uri 'none'";
// Policy first, so nothing the markup contains can run before it applies. A second doctype
// or html element in a full document merges into the first, and CSP can only tighten.
export function managedSrcdoc(html: string, mode: 'fragment' | 'document'): string {
  const meta = `<!doctype html><meta http-equiv="Content-Security-Policy" content="${policy}">`;
  return mode === 'document' ? meta + html : `${meta}<meta name="color-scheme" content="light dark"><style>body{margin:8px;font:13px -apple-system,BlinkMacSystemFont,sans-serif}</style>${html}`;
}
