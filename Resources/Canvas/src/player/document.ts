import type { DocumentState, InteractionSnapshot } from '../engine/protocol.ts';
import { screensOf, entryScreenOf, flowsOf } from '../renderer/flow.ts';
import type { FlowScreen, Flow } from '../renderer/flow.ts';
// `document.json` of an exported player: everything the read-only player needs to draw a checkpoint, and nothing that lets it edit one.
// The player page embeds this same object (see html.ts), so it never has to fetch anything to start.
export const PLAYER_FORMAT = 'fd-canvas-player-1';
export const PLAYER_DATA_ID = 'fd-player-data';
// `index.html` is `player.html` under the name the phone viewer opens first (it prefers `index.html` over any other page).
export const PLAYER_FILES = { entry: 'player.html', index: 'index.html', script: 'player.js', document: 'document.json' } as const;
export type PlayerViewport = { id: string; width: number; height: number };
export type PlayerDocument = {
  format: typeof PLAYER_FORMAT; checkpointId: string; treeHash: string; engineVersion: string; rendererVersion: string;
  entryScreen: string; screens: FlowScreen[]; viewports: PlayerViewport[]; flows: Flow[];
  document: DocumentState; interaction: InteractionSnapshot | null; stylesheet: string;
};
export type PlayerInput = {
  checkpointId: string; treeHash: string; engineVersion: string; rendererVersion: string; state: DocumentState;
  /** Declared (or implicit) viewports; the one named `defaultViewport` is listed first and is the player's default. */
  viewports: PlayerViewport[]; defaultViewport: string; interaction: InteractionSnapshot | null; stylesheet: string;
};
export function playerDocument(input: PlayerInput): PlayerDocument {
  const viewports = [...input.viewports.filter(v => v.id === input.defaultViewport), ...input.viewports.filter(v => v.id !== input.defaultViewport)]
    .map(({ id, width, height }) => ({ id, width, height }));
  return { format: PLAYER_FORMAT, checkpointId: input.checkpointId, treeHash: input.treeHash, engineVersion: input.engineVersion, rendererVersion: input.rendererVersion,
    entryScreen: entryScreenOf(input.state), screens: screensOf(input.state), viewports, flows: flowsOf(input.state),
    document: input.state, interaction: input.interaction, stylesheet: input.stylesheet };
}
