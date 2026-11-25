// Play mode of the live canvas: the preview shows one screen at a time and a control that names a screen (`navigate`) switches it.
// It is a view setting of the preview frame. This controller is given the preview's message channel and nothing else, so it cannot
// reach the engine: nothing in Play mode is a command, an edit or a commit.
export type PlayCall = (message: { kind: 'play'; enabled: boolean }) => Promise<unknown>;
export class PlayMode {
  enabled = false;
  private readonly call: PlayCall;
  private readonly changed: (enabled: boolean) => void;
  constructor(call: PlayCall, changed: (enabled: boolean) => void = () => { }) { this.call = call; this.changed = changed; }
  /** Turns Play mode on or off in the preview; the mode only changes once the preview has confirmed it. */
  async toggle(): Promise<boolean> {
    const next = !this.enabled, result = await this.call({ kind: 'play', enabled: next }) as { error?: string } | undefined;
    if (result?.error) throw new Error(result.error);
    this.enabled = next; this.changed(next);
    return next;
  }
}
