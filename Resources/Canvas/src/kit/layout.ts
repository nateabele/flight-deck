import type { PreviewNode } from '../engine/protocol.ts';
import { profiles } from './profiles.ts';
export type Environment = { osProfile: keyof typeof profiles; controlSize: 'mini' | 'small' | 'regular' | 'large'; disabled: boolean; };
export const defaultEnvironment: Environment = { osProfile: 'macOS-15-v2', controlSize: 'regular', disabled: false };
export function environment(node: PreviewNode, parent: Environment): Environment {
  return { osProfile: (node.props.osProfile ?? parent.osProfile) as Environment['osProfile'], controlSize: (node.props.controlSize ?? parent.controlSize) as Environment['controlSize'], disabled: parent.disabled || node.props.disabled === true || node.props.enabled === false };
}
export function layoutStyles(node: PreviewNode, type: string, env: Environment): Record<string, string> {
  const p = node.props, result: Record<string, string> = {};
  for (const key of ['width', 'height', 'gap', 'padding', 'minWidth', 'minHeight']) {
    if (p[key] !== undefined) result[key.replace(/[A-Z]/g, c => '-' + c.toLowerCase())] = `${p[key]}px`;
  }
  result['--kit-font-size'] = `${profiles[env.osProfile].Button[env.controlSize].font}px`;
  if (p.accent) result['--kit-accent'] = p.accent as string;
  const metric = (profiles[env.osProfile] as Record<string, Record<string, { height: number; width: number; font: number; horizontalPadding?: number; thumbWidth?: number; thumbHeight?: number; trackHeight?: number; }>>)[(type === 'Toggle' && p.style === 'checkbox') || type === 'RadioButton' ? 'Checkbox' : type]?.[env.controlSize];
  if (metric) {
    result['--kit-control-height'] = `${metric.height}px`;
    result['--kit-font-size'] = `${metric.font}px`;
    // Native alignment width minus measured system-font advance determines chrome
    // padding for all labels. Never stamp the reference title's width on a real button.
    if (['Toggle', 'Stepper'].includes(type)) result['--kit-control-width'] = `${metric.width}px`;
    if (type === 'Button') result['--kit-button-padding'] = `${metric.horizontalPadding}px`;
    if (type === 'Slider') {
      result['--kit-slider-thumb-width'] = `${metric.thumbWidth}px`;
      result['--kit-slider-thumb-height'] = `${metric.thumbHeight}px`;
      result['--kit-slider-track-height'] = `${metric.trackHeight}px`;
    }
  }
  if (p.alignment) result['align-items'] = ({ leading: 'flex-start', center: 'center', trailing: 'flex-end', stretch: 'stretch' } as Record<string, string>)[p.alignment as string];
  if (p.distribution) result['justify-content'] = ({ start: 'flex-start', center: 'center', end: 'flex-end', spaceBetween: 'space-between' } as Record<string, string>)[p.distribution as string];
  return result;
}
