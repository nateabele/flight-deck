import { STATIC_POLICY } from '../renderer/static.ts';
import { PLAYER_DATA_ID, PLAYER_FILES } from './document.ts';
const escapeText = (value: string) => value.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const escapeAttribute = (value: string) => escapeText(value).replace(/"/g, '&quot;');
// The static page policy plus the one script it needs: `player.js` from the same folder. Still no network, no inline script, no eval.
export const PLAYER_POLICY = STATIC_POLICY.replace("script-src 'none'", "script-src 'self'").replace("form-action 'none'", "connect-src 'none'; form-action 'none'");
/**
 * The player's entry page. The comp's data is embedded as an inert JSON block, so the page starts with no request but its own
 * script and the kit stylesheet. `<` is written `<` inside the block: nothing in the comp can close it or open a tag.
 */
export function renderPlayerHtml(documentJson: string, page: { title: string; stylesheet: string; width: number }): string {
  const data = documentJson.trim().replace(/</g, '\\u003c');
  return `<!doctype html>\n<html lang="en"><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="${escapeAttribute(PLAYER_POLICY)}">`
    + `<meta name="viewport" content="width=${page.width}, initial-scale=1"><title>${escapeText(page.title)}</title><link rel="stylesheet" href="${escapeAttribute(page.stylesheet)}">`
    + `<style>html,body{margin:0}</style></head>`
    + `<body><main id="fd-player"></main><script type="application/json" id="${PLAYER_DATA_ID}">${data}</script><script src="${PLAYER_FILES.script}"></script></body></html>\n`;
}
