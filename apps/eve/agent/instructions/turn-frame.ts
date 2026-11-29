import { defineDynamic, defineInstructions } from 'eve/instructions';
import {
  channelText,
  renderTurnFrame,
} from '../lib/persona/turn-frame';

/**
 * Per-turn behavior frame, rendered as the last dynamic system block.
 *
 * The filename is load-bearing: `persona.ts` and `post-memory.ts` sort before
 * it, so the static persona and the per-turn memory stay in the cached prefix
 * and only this small frame changes at the end. Renaming it changes the cache
 * layout; check a fresh context snapshot afterwards.
 */
export default defineDynamic(async (ctx) => {
  const content = renderTurnFrame(
    channelText(ctx, 'internal'),
    channelText(ctx, 'origin'),
  );
  return content ? defineInstructions({ content }) : null;
});
