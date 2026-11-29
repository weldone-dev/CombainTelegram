#!/usr/bin/env node
/**
 * Read-only helper for scripts/eve-watch.sh.
 *
 * The watchdog needs one value the HTTP API does not expose: the highest
 * message id Eve has applied for a chat (`EveSessionState.lastHisMessageId`).
 * Without it, a deliberately ignored message looks exactly like a failed turn.
 *
 * Usage:
 *   node scripts/eve-watch-db.mjs state <personaId> <accountId> <chatId>
 *   node scripts/eve-watch-db.mjs event <personaId> <accountId> <chatId>
 *
 * `state` prints the stored JSON state (`{}` when the chat has no state yet).
 * `event` prints `{ "id": …, "payload": "…" }` for the newest EveEvent row;
 * the watchdog uses its `sessionId` to replay a message that never got a turn.
 */
import { DatabaseSync } from 'node:sqlite';
import { fileURLToPath } from 'node:url';

const [command, personaId, accountId, chatId] = process.argv.slice(2);
const databasePath = fileURLToPath(
  new URL('../packages/database/prisma/dev.db', import.meta.url),
);

if (command !== 'state' && command !== 'event') {
  process.stderr.write(`unknown command: ${command ?? ''}\n`);
  process.exit(2);
}
if (!personaId || !accountId || !chatId) {
  process.stderr.write(`${command} needs personaId, accountId and chatId\n`);
  process.exit(2);
}

try {
  const db = new DatabaseSync(databasePath, { readOnly: true });
  if (command === 'state') {
    const row = db
      .prepare(
        `select state from EveSessionState
          where personaId = ? and accountId = ? and chatId = ?
          order by rowid desc limit 1`,
      )
      .get(personaId, accountId, Number(chatId));
    process.stdout.write(row?.state ?? '{}');
  } else {
    const row = db
      .prepare(
        `select id, payload from EveEvent
          where personaId = ? and accountId = ? and chatId = ?
          order by createdAt desc limit 1`,
      )
      .get(personaId, accountId, Number(chatId));
    process.stdout.write(JSON.stringify(row ?? {}));
  }
} catch (error) {
  process.stderr.write(`${error instanceof Error ? error.message : error}\n`);
  process.exit(1);
}
