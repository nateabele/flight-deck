import { annotationSchema } from './protocol.ts';
import type { Annotation, AnnotationCommand, DocumentState } from './protocol.ts';
import { fail } from './model.ts';

// Anchors use authored public text only. DOM text/value would persist private typing.
export function authoredFallback(state: DocumentState, nodeId: string, cropHash: string | null) {
  const node = Object.hasOwn(state.nodes, nodeId) ? state.nodes[nodeId] : undefined;
  if (!node) fail('annotation-anchor', 'element was not present at subjectRevision');
  const ancestry: string[] = []; let child = nodeId;
  while (child !== state.rootId) {
    const parent = Object.values(state.nodes).find(n => n.children.includes(child));
    if (!parent || ancestry.length >= 256) fail('annotation-anchor', 'invalid authored ancestry');
    ancestry.unshift(parent.id); child = parent.id;
  }
  const label = ['accessibilityLabel', 'title', 'label', 'placeholder', 'text'].map(key => node.props[key]).find(v => typeof v === 'string') ?? node.type;
  // Native canonical JSON refuses lone surrogates. A UTF-16 limit must not split
  // the final emoji and turn an otherwise valid public label into untransportable data.
  let boundedLabel = String(label).slice(0, 1024);
  const last = boundedLabel.charCodeAt(boundedLabel.length - 1);
  if (last >= 0xd800 && last <= 0xdbff) boundedLabel = boundedLabel.slice(0, -1);
  return { label: boundedLabel, ancestry, cropHash };
}
export function changeAnnotation(threads: Map<string, Annotation>, command: AnnotationCommand, subject?: DocumentState): Annotation {
  const previous = threads.get(command.threadId);
  if (command.kind === 'annotation.create') {
    if (previous) fail('annotation-identity', 'thread ID already exists');
    if (!subject || subject.revision !== command.subjectRevision) fail('annotation-anchor', 'unknown rendered subjectRevision');
    return annotationSchema.parse({ threadId: command.threadId, nodeId: command.nodeId, subjectRevision: command.subjectRevision,
      text: command.text, status: 'open', fallback: authoredFallback(subject, command.nodeId, command.cropHash), replies: [], actorId: command.actorId });
  }
  if (!previous) fail('annotation-identity', 'unknown thread');
  const next = structuredClone(previous);
  if (command.kind === 'annotation.reply') next.replies.push({ id: command.eventId, actorId: command.actorId, text: command.text });
  else next.status = command.kind === 'annotation.resolve' ? 'resolved' : 'open';
  return annotationSchema.parse(next);
}
/** A thread is an orphan when its node is gone, or when the node there now is another incarnation of the ID than the one its subject revision showed. */
export function annotationView(threads: Iterable<Annotation>, current: DocumentState, sameIncarnation: (nodeId: string, subjectRevision: string) => boolean = () => true) {
  return [...threads].map(thread => ({ ...structuredClone(thread), orphan: !Object.hasOwn(current.nodes, thread.nodeId) || !sameIncarnation(thread.nodeId, thread.subjectRevision) }));
}
