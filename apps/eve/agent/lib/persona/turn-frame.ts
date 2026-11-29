/**
 * Per-turn engine frame (`intent=…; bubbles=…`, quote/media/jailbreak hints).
 *
 * It is a system block, not a prefix glued to his message: the user history
 * must contain only what he actually wrote and the frame must not accumulate
 * there turn after turn.
 */

type JsonRecord = Record<string, unknown>;

function recordOf(value: unknown): JsonRecord {
  return value && typeof value === 'object' && !Array.isArray(value)
    ? (value as JsonRecord)
    : {};
}

/** Channel metadata is the only dynamic surface that sees the current turn. */
export function channelText(
  ctx: { channel?: { metadata?: unknown } },
  key: string,
): string {
  const metadata = recordOf(ctx.channel?.metadata);
  const value = metadata[key];
  return typeof value === 'string' ? value.trim() : '';
}

export function renderTurnFrame(frame: string, origin: string): string {
  const value = frame.trim();
  if (!value) return '';
  const label =
    origin === 'inbound' || origin === 'deferred' || origin === ''
      ? '# Служебная рамка хода'
      : '# Событие (не его сообщение)';
  return `${label}\n${value}`;
}
