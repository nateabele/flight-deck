import { buildPlayerBundle } from '../../player-bundle.ts';
// The player bundle the shell embeds, built once per test process.
let built: ReturnType<typeof buildPlayerBundle> | undefined;
export const playerBundle = () => (built ??= buildPlayerBundle());
export const playerOptions = async () => ({ player: { js: (await playerBundle()).js } });
