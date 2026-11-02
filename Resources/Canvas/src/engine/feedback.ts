import { feedbackContextSchema } from './protocol.ts';
import type { Annotation, FeedbackContext, Json } from './protocol.ts';
import { hashJson } from './hash.ts';
import { hashBytes } from '../host/storage.ts';
import { fail } from './model.ts';
export const MAX_FEEDBACK_BYTES = 256 * 1024;
export function contextBytes(input: FeedbackContext): Uint8Array {
  const context = feedbackContextSchema.parse(input);
  const bytes = new TextEncoder().encode(JSON.stringify(context));
  if (bytes.length > MAX_FEEDBACK_BYTES) fail('feedback-bounds', 'Feedback exceeds 256 KiB; send fewer comments.');
  return bytes;
}
export function freezeFeedback(canvasId: string, subjectRevision: string, selection: FeedbackContext['selection'], threads: Annotation[], action: NonNullable<FeedbackContext['action']>, checkpointId?: string) {
  const context = feedbackContextSchema.parse(structuredClone({ schemaVersion: 1, canvasId, subjectRevision, selection, threads, action, ...(checkpointId ? { checkpointId } : {}) }));
  return { context, contextHash: hashBytes(contextBytes(context)) };
}
export function validateFrozenFeedback(context: FeedbackContext, canvasId: string, threads: Map<string, Annotation>, hasAnchor: (revision: string, nodeId?: string) => boolean, knownThread?: (thread: Annotation) => boolean) {
  if (context.canvasId !== canvasId || !hasAnchor(context.subjectRevision) || context.selection && !hasAnchor(context.selection.subjectRevision, context.selection.nodeId)) fail('feedback-context', 'unknown feedback subject');
  if (new Set(context.threads.map(t => t.threadId)).size !== context.threads.length) fail('feedback-context', 'duplicate included thread');
  for (const thread of context.threads) if (!(knownThread?.(thread) ?? (hashJson(thread as unknown as Json) === hashJson((threads.get(thread.threadId) ?? null) as unknown as Json)))) fail('feedback-context', 'included thread differs from frozen committed feedback');
}
export function feedbackBlobRefs(context: FeedbackContext) { return context.threads.flatMap(t => t.fallback.cropHash ? [t.fallback.cropHash] : []); }
