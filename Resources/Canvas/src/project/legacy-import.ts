import { CanvasError } from '../engine/model.ts';
import type { Command, Json } from '../engine/protocol.ts';
import { analyzeHtml, managedHtmlNode } from './html.ts';
// A legacy Visual Companion screen is HTML, not canvas history. Importing it makes a NEW, labeled branch holding one
// ManagedHTML node: the fork records where the branch began, and nothing claims the HTML descended from any earlier
// event, checkpoint or restore. Both steps carry event IDs derived from the import ID, so a retry, or a restart
// between them, finishes the same import and never makes a second one.
export type LegacyImportInput = { importId: string; html: string; title?: string; actorId: string };
export type LegacyImportHost = {
  submit(command: Command | { kind: 'branch.fork'; eventId: string; actorId: string; branchId: string; label: string; expectedRevision: string }): Promise<unknown>;
  head(): { revision: string; branchId: string; rootId: string };
  committed(eventId: string): { revision: string } | undefined;
};
export async function importLegacyHtml(host: LegacyImportHost, input: LegacyImportInput): Promise<Json> {
  if (!/^[\w.-]{1,64}$/.test(input.importId)) throw new CanvasError('import_request', 'importId is 1-64 letters, digits, dot, dash or underscore');
  analyzeHtml(input.html);
  const forkId = `legacy-import:${input.importId}:fork`, insertId = `legacy-import:${input.importId}:insert`;
  const branchId = `legacy-${input.importId}`, nodeId = `legacy-html-${input.importId}`;
  const label = `Imported legacy HTML: ${input.title?.trim() || input.importId}`.slice(0, 200);
  const done = host.committed(insertId);
  if (done) return { branchId, nodeId, revision: done.revision, label, duplicate: true };
  let fork = host.committed(forkId);
  if (!fork) {
    await host.submit({ kind: 'branch.fork', eventId: forkId, actorId: input.actorId, branchId, label, expectedRevision: host.head().revision });
    fork = host.committed(forkId)!;
  }
  const { rootId } = host.head();
  await host.submit({ eventId: insertId, actorId: input.actorId, scopeId: rootId, branchId, baseRevision: fork.revision, transactionId: insertId,
    operations: [{ op: 'insert', parentId: rootId, beforeId: null, node: managedHtmlNode(nodeId, input.html, { title: input.title }) }] });
  return { branchId, nodeId, revision: host.head().revision, label, duplicate: false };
}
