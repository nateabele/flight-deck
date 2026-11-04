import { z } from 'zod';
import { resourceSchema, resourceReferenceSchema, actionSchema, jsonSchema } from './protocol.ts';
import type { Resource, Action, DocumentState, Conflict, Json, PreviewNode } from './protocol.ts';
import { descendants, fail } from './model.ts';
import { hashJson } from './hash.ts';
import { validateKitManifest, componentResource } from '../kit/resources.ts';
import type { KitManifest } from '../kit/resources.ts';
import { canonicalType, catalog } from '../kit/catalog.ts';

const inheritedContextSchema = z.strictObject({ osProfile: z.string(), controlSize: z.string(), appearance: z.string(), disabled: z.boolean(),
  accent: z.string().nullable().optional(), resources: z.array(resourceReferenceSchema), actions: z.array(z.string()), nodeRefs: z.array(z.string()) });
export type InheritedContext = z.infer<typeof inheritedContextSchema>;
export const defaultContext = (): InheritedContext => ({ osProfile: 'macOS-15-v2', controlSize: 'regular', appearance: 'system', disabled: false, accent: null, resources: [], actions: [], nodeRefs: [] });
export const dependencySnapshotSchema = z.strictObject({ schemaVersion: z.union([z.literal(1), z.literal(2)]), resources: z.array(resourceSchema),
  actions: z.array(actionSchema), kit: jsonSchema.nullable(), nodeReferences: z.array(z.strictObject({ from: z.string(), to: z.string() })), inheritedContext: inheritedContextSchema.default(defaultContext) })
  .refine(snapshot => snapshot.schemaVersion === 1 || snapshot.inheritedContext.accent !== undefined, 'v2 captures require an explicit effective accent context');
export type DependencySnapshot = z.infer<typeof dependencySnapshotSchema>;
export type DependencySnapshotInput = z.input<typeof dependencySnapshotSchema>;
export type DependencyEnvironment = { resources: Resource[]; actions: Action[]; kit: KitManifest | null; };
export const emptyDependencies = (): DependencyEnvironment => ({ resources: [], actions: [], kit: null });
export function validateResource(resource: Resource) {
  if (resource.blobHash) {
    const { hash, ...metadata } = resource;
    if (hash !== hashJson(metadata)) fail('hash', `resource semantic hash differs: ${resource.resourceId}`);
  }
}
export function registerDependency(index: Map<string, Resource | Action>, value: Resource | Action) {
  const key = JSON.stringify(['resourceId' in value ? 'resource' : 'action', 'resourceId' in value ? value.resourceId : value.actionId, value.version]);
  if ('resourceId' in value) validateResource(value);
  const existing = index.get(key);
  if (existing && hashJson(existing) !== hashJson(value)) fail('dependency', 'registered dependency versions are immutable');
  index.set(key, value);
}
// v1 is only for validating already committed history under its recorded semantics.
// New capture and restore planning always use v2; old hashes must never be rewritten.
export function semanticNodeReferences(node: PreviewNode, version: 1 | 2 = 2): string[] {
  const refs = node.props.nodeRefs === undefined ? [] : z.array(z.string().min(1)).parse(node.props.nodeRefs);
  if (version === 2 && canonicalType(node.type) === 'Label' && typeof node.props.forId === 'string') refs.push(node.props.forId);
  // v1 persisted repeated edges verbatim; deduplicating them changes old blob hashes.
  // A flow link names a screen of the same document, so it is a reference exactly like nodeRefs (v2 only: v1 hashes were recorded before it existed).
  if (version === 2 && typeof node.props.navigate === 'string') refs.push(node.props.navigate);
  return version === 1 ? refs : [...new Set(refs)];
}
export function danglingReferences(state: DocumentState): Conflict[] {
  return Object.values(state.nodes).flatMap(node => semanticNodeReferences(node).flatMap(to => Object.hasOwn(state.nodes, to) ? [] : [{ code: 'dependency' as const, nodeIds: [node.id, to], explanation: `cross-node reference ${node.id} -> ${to} would be dangling; explicitly expand scope, repair the binding, or cancel` }]));
}
export function withNodeContext(context: InheritedContext, node: PreviewNode, version: 1 | 2 = 2): InheritedContext {
  const resources = new Map(context.resources.map(ref => [ref.resourceId, ref]));
  if (node.props.resourceRefs !== undefined) for (const ref of z.array(resourceReferenceSchema).parse(node.props.resourceRefs)) resources.set(ref.resourceId, ref);
  return { osProfile: typeof node.props.osProfile === 'string' ? node.props.osProfile : context.osProfile,
    controlSize: typeof node.props.controlSize === 'string' ? node.props.controlSize : context.controlSize,
    appearance: typeof node.props.appearance === 'string' ? node.props.appearance : context.appearance,
    ...(version === 2 ? { accent: typeof node.props.accent === 'string' ? node.props.accent.toLowerCase() : context.accent ?? null } : {}),
    disabled: context.disabled || node.props.disabled === true || node.props.enabled === false,
    resources: [...resources.values()].sort((a, b) => a.resourceId < b.resourceId ? -1 : a.resourceId > b.resourceId ? 1 : 0),
    actions: [...new Set([...context.actions, ...(typeof node.props.action === 'string' ? [node.props.action] : [])])].sort(),
    nodeRefs: [...new Set([...context.nodeRefs, ...semanticNodeReferences(node, version)])].sort() };
}
export function inheritedContext(state: DocumentState, scopeId: string, initial = defaultContext(), version: 1 | 2 = 2): InheritedContext {
  const parents = new Map<string, string>();
  for (const node of Object.values(state.nodes)) for (const child of node.children) parents.set(child, node.id);
  const ancestry: string[] = []; let id = parents.get(scopeId);
  while (id !== undefined) { ancestry.push(id); id = parents.get(id); }
  const result = ancestry.reverse().reduce((context, id) => withNodeContext(context, state.nodes[id], version), structuredClone(initial));
  if (version === 1) delete result.accent;
  return result;
}
export function compareInheritedContext(expected: InheritedContext, current: InheritedContext, root: PreviewNode, version: 1 | 2 = 2): Conflict[] {
  const before = withNodeContext(expected, root, version), after = withNodeContext(current, root, version);
  const fields = (Object.keys(before) as (keyof InheritedContext)[]).filter(key => hashJson(before[key] as Json) !== hashJson(after[key] as Json));
  return fields.length ? [{ code: 'dependency', nodeIds: [root.id], explanation: `inherited profile/provider/token/action context changed (${fields.join(', ')}); expand scope or explicitly isolate pinned dependencies` }] : [];
}
export function captureDependencies(state: DocumentState, scopeId: string, environment: DependencyEnvironment, retainedExternalReferences = false, initialContext = defaultContext(), version: 1 | 2 = 2): DependencySnapshot {
  const resources = new Map<string, Resource>(), actions = new Map<string, Action>();
  const context = inheritedContext(state, scopeId, initialContext, version);
  const add = (reference: z.infer<typeof resourceReferenceSchema>) => {
    const found = environment.resources.find(r => r.resourceId === reference.resourceId && r.version === reference.version && r.hash === reference.hash);
    if (!found) fail('dependency', `missing resource ${reference.resourceId}@${reference.version}`);
    if (resources.has(found.resourceId)) {
      if (hashJson(resources.get(found.resourceId)!) !== hashJson(found)) fail('dependency', 'incompatible resource versions');
      return;
    }
    validateResource(found); resources.set(found.resourceId, found); found.dependencies.forEach(add);
  };
  const addAction = (id: string) => {
    const action = environment.actions.find(a => a.actionId === id);
    if (action) { actions.set(action.actionId, action); if (action.resource) add(action.resource); }
  };
  context.resources.forEach(add); context.actions.forEach(addAction);
  const nodeReferences: DependencySnapshot['nodeReferences'] = context.nodeRefs.map(to => ({ from: scopeId, to }));
  if (!retainedExternalReferences) for (const ref of nodeReferences) if (!Object.hasOwn(state.nodes, ref.to)) fail('dependency', `missing inherited cross-node reference ${ref.to}`);
  for (const id of descendants(state, scopeId)) {
    const node = state.nodes[id];
    if (node.props.resourceRefs !== undefined) z.array(resourceReferenceSchema).parse(node.props.resourceRefs).forEach(add);
    if (typeof node.props.action === 'string') {
      // Kit actions may be local UI signals without a registered external action.
      addAction(node.props.action);
    }
    for (const to of semanticNodeReferences(node, version)) {
      if (!retainedExternalReferences && !Object.hasOwn(state.nodes, to)) fail('dependency', `missing cross-node reference ${to}`);
      nodeReferences.push({ from: id, to });
    }
    if (Object.hasOwn(catalog, canonicalType(node.type))) { if (environment.kit) componentResource(environment.kit, node.type); }
    else {
      // A project component (rendered by the isolated adapter) is pinned as the resource registered under its type name.
      // Without the kit manifest (journal replay) an unregistered type is not this function's to refuse.
      const project = environment.resources.find(r => r.resourceId === `project.component:${node.type}`);
      if (project) add({ resourceId: project.resourceId, version: project.version, hash: project.hash });
      else if (environment.kit) fail('dependency', `component ${node.type} is not in the built-in kit; register it with project.register so a checkpoint can pin it`);
    }
  }
  return dependencySnapshotSchema.parse(structuredClone({ schemaVersion: version,
    resources: [...resources.values()].sort((a, b) => a.resourceId < b.resourceId ? -1 : a.resourceId > b.resourceId ? 1 : 0),
    actions: [...actions.values()].sort((a, b) => a.actionId < b.actionId ? -1 : a.actionId > b.actionId ? 1 : 0),
    kit: environment.kit, nodeReferences, inheritedContext: context }));
}
export function validateDependencies(input: unknown): DependencySnapshot {
  const snapshot = dependencySnapshotSchema.parse(structuredClone(input));
  snapshot.resources.forEach(validateResource);
  if (snapshot.kit) validateKitManifest(snapshot.kit, 'retained');
  if (new Set(snapshot.resources.map(r => r.resourceId)).size !== snapshot.resources.length || new Set(snapshot.actions.map(a => a.actionId)).size !== snapshot.actions.length) fail('dependency', 'duplicate dependency');
  for (const resource of snapshot.resources) for (const ref of resource.dependencies) {
    if (!snapshot.resources.some(r => r.resourceId === ref.resourceId && r.version === ref.version && r.hash === ref.hash)) fail('dependency', 'missing transitive dependency');
  }
  for (const action of snapshot.actions) if (action.resource && !snapshot.resources.some(r => r.resourceId === action.resource!.resourceId && r.version === action.resource!.version && r.hash === action.resource!.hash)) fail('dependency', 'missing action dependency');
  return snapshot;
}
export function compareDependencies(snapshot: Pick<DependencySnapshot, 'resources' | 'actions' | 'kit' | 'nodeReferences'>, current: DependencyEnvironment, state: DocumentState, restoredIds: Set<string>): Conflict[] {
  const conflicts: Conflict[] = [];
  const conflict = (explanation: string) => conflicts.push({ code: 'dependency', nodeIds: [], explanation });
  for (const resource of snapshot.resources) {
    if (!current.resources.some(r => hashJson(r) === hashJson(resource))) conflict(`missing or changed shared ${resource.kind}: ${resource.resourceId}@${resource.version}; expand scope or isolate explicitly`);
  }
  for (const action of snapshot.actions) if (!current.actions.some(a => hashJson(a) === hashJson(action))) conflict(`changed action ${action.actionId}@${action.version}`);
  if (snapshot.kit) {
    const pinned = validateKitManifest(snapshot.kit, 'retained');
    for (const pin of pinned.resources) if (!current.kit?.resources.some(p => p.resource.resourceId === pin.resource.resourceId && p.resource.version === pin.resource.version && p.resource.hash === pin.resource.hash && p.blobHash === pin.blobHash))
      conflict(`missing version ${pin.resource.resourceId}@${pin.resource.version}; read-only/export or explicit migration required`);
  }
  for (const ref of snapshot.nodeReferences) if (restoredIds.has(ref.from) && !restoredIds.has(ref.to) && !Object.hasOwn(state.nodes, ref.to)) conflict(`missing cross-node reference ${ref.to}`);
  return conflicts;
}
export function dependencyHash(snapshot: DependencySnapshot): string { return hashJson(snapshot as unknown as Json); }
