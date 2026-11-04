import type { PlayerDocument } from './document.ts';
// Which screen and viewport a player URL selects: `#<screenId>` and `?size=<viewportId>`. Anything unknown falls back to the entry
// screen and the default (first) viewport, so a stale or hand-edited link still shows the comp.
export function resolveLocation(doc: Pick<PlayerDocument, 'entryScreen' | 'screens' | 'viewports'>, hash: string, search: string): { screen: string; viewport: string } {
  let wanted = hash.startsWith('#') ? hash.slice(1) : hash;
  try { wanted = decodeURIComponent(wanted); } catch { /* a malformed escape names no screen */ }
  const screen = doc.screens.some(s => s.id === wanted) ? wanted : doc.entryScreen;
  const size = new URLSearchParams(search).get('size');
  const viewport = doc.viewports.find(v => v.id === size) ?? doc.viewports[0];
  return { screen, viewport: viewport.id };
}
