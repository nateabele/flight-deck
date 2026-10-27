import type { PreviewNode } from '../engine/protocol.ts';
export type Constraints = { kind: 'number'; min: number; max: number; step: number; } | { kind: 'text'; maxLength: number | null; } | { kind: 'none'; };
export function constraintsFor(node: PreviewNode, type: string): Constraints {
  if (type === 'Slider' || type === 'Stepper') return { kind: 'number', min: Number(node.props.min ?? 0), max: Number(node.props.max ?? 1), step: Number(node.props.step ?? 0.1) };
  if (['TextField', 'SearchField', 'SecureField', 'TextEditor'].includes(type)) return { kind: 'text', maxLength: node.props.maxLength === undefined ? null : Number(node.props.maxLength) };
  return { kind: 'none' };
}
export function compatibleValue(value: string, constraints: Constraints): boolean {
  if (constraints.kind === 'text') return constraints.maxLength === null || value.length <= constraints.maxLength;
  if (constraints.kind !== 'number') return true;
  const n = Number(value);
  if (!value.trim() || !Number.isFinite(n) || n < constraints.min || n > constraints.max) return false;
  const steps = (n - constraints.min) / constraints.step;
  return Number.isFinite(steps) && Math.abs(steps - Math.round(steps)) <= Math.max(1e-7, Math.abs(steps) * Number.EPSILON * 4);
}
// Browser sanitization must not decide how an incompatible private draft resets. The
// plan prepares this fallback before touching DOM; the live phase only chooses whether
// changed constraints permit restoring the old dirty value.
export function normalizedValue(value: string, constraints: Constraints): string {
  if (constraints.kind === 'text') return constraints.maxLength === null ? value : value.slice(0, constraints.maxLength);
  if (constraints.kind !== 'number') return value;
  const { min, max, step } = constraints;
  const raw = Number(value), bounded = Math.max(min, Math.min(max, Number.isFinite(raw) && value.trim() ? raw : min));
  const steps = (bounded - min) / step, maxSteps = Math.floor((max - min) / step + 1e-9);
  if (!Number.isFinite(steps) || !Number.isFinite(maxSteps)) return String(min);
  const snapped = min + Math.min(maxSteps, Math.round(steps)) * step;
  return String(Number.isFinite(snapped) ? Math.max(min, Math.min(max, snapped)) : min);
}
