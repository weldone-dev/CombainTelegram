#!/usr/bin/env bash
#
# Eve watchdog for the live Telegram chat.
#
# Runs a cheap check every EVE_WATCH_TICK seconds (default 60):
#   1. dashboard/API/Eve ports and llm-proxy health;
#   2. overdue deferred turns and stuck queue rows;
#   3. the watched chat: an incoming message that no turn has applied yet
#      (deliberate ignores advance `lastHisMessageId`, failures do not);
#   4. fresh Eve traces for expired/invalid model credentials;
#   5. crashes in the dev log.
#
# Safe repairs are automatic: start a dead dev stack, restart the llm-proxy,
# fire overdue turns, and put Eve back on the local proxy when the direct
# OpenCode key stopped working. Anything else is escalated to a fresh Orca
# agent (one per signature per 30 minutes, at most three per hour) and shown
# with a desktop notification. The watchdog never sends Telegram messages.
#
# Usage:
#   bash scripts/eve-watch.sh            # loop forever
#   bash scripts/eve-watch.sh --once     # one check, then exit (testing)
#   EVE_WATCH_ESCALATE=0 ... --once      # do not launch agents while testing
#
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

STATE_DIR="${EVE_WATCH_DIR:-/tmp/opencode/eve-watch}"
LOG="$STATE_DIR/watch.log"
INCIDENTS="$STATE_DIR/incidents.log"
LOCK="$STATE_DIR/lock"
DEV_LOG="${EVE_WATCH_DEV_LOG:-/tmp/opencode/dev.log}"
TICK="${EVE_WATCH_TICK:-60}"
UNANSWERED_SEC="${EVE_WATCH_UNANSWERED_SEC:-300}"
OVERDUE_SEC="${EVE_WATCH_OVERDUE_SEC:-120}"
REPLAY_MAX_AGE="${EVE_WATCH_REPLAY_MAX_AGE:-21600}"
ESCALATE="${EVE_WATCH_ESCALATE:-1}"
ORCA="${ORCA_CLI_COMMAND:-orca-ide}"
# Orca chat that receives incident and repair reports. Ask the watchdog chat
# itself for its id (`orca agent list`) if it is ever recreated.
ORCA_CHAT="${EVE_WATCH_ORCA_CHAT:-84d7b938-b5a1-43ca-bfb2-feaa465f5713}"

API="http://127.0.0.1:4001"
EVE="http://127.0.0.1:4020"
DASH="http://127.0.0.1:4000"
PROXY="http://127.0.0.1:4100"

PERSONA="cmwycejvu000wzg0g0tg9hety"
ACCOUNT="cmwrzlyl7000ceq0g1yyvi29t"
CHAT="1830539716"
MODEL="deepseek-v4.1-flash"
PROXY_BASE="http://127.0.0.1:4100/v1"

TOKEN="$(grep -m1 '^EVE_TOKEN=' apps/api/.env 2>/dev/null | cut -d= -f2-)"

PAUSE_FILE="$STATE_DIR/paused"
CHECK_FILE="$STATE_DIR/check-request"

mkdir -p "$STATE_DIR"
touch "$LOG" "$INCIDENTS"

log() { printf '%s %s\n' "$(date -Is)" "$*" >>"$LOG"; }
incident() {
  printf '%s %s\n' "$(date -Is)" "$*" >>"$INCIDENTS"
  log "INCIDENT $*"
}
orca_notify() {
  local subject="$1" body="$2"
  [ -n "$ORCA_CHAT" ] || return 0
  "$ORCA" orchestration send \
    --to "orca_session_id:$ORCA_CHAT" \
    --subject "$subject" \
    --body "$body" \
    --type status --json >>"$LOG" 2>&1 ||
    log "orca notify failed: $subject"
}

notify() {
  local urgency="${1:-normal}" text="${2:-}" subject
  notify-send -a "Eve watchdog" --urgency="$urgency" "Eve watchdog" "$text" \
    >/dev/null 2>&1 || true
  # Routine auto-repairs stay on the desktop. The Orca chat is only woken when
  # a repair failed or a human decision is needed, so it does not echo every
  # successful restart back into the conversation.
  [ "$urgency" = "critical" ] || return 0
  subject="Сторож: ${text:0:80}"
  orca_notify "$subject" "$text

$(date -Is)"
}

http_code() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time "$2" "$1" 2>/dev/null)" || true
  printf '%s' "${code:-000}"
}

api_get() {
  curl -sS --max-time 10 -H "x-eve-token: $TOKEN" "$API$1" 2>/dev/null || true
}
api_post() {
  local body="${2:-}"
  [ -n "$body" ] || body='{}'
  curl -sS --max-time 25 -X POST -H "content-type: application/json" \
    -H "x-eve-token: $TOKEN" -d "$body" "$API$1" 2>/dev/null || true
}

ports_up() {
  [ "$(http_code "$API/health" 4)" != "000" ] &&
    [ "$(http_code "$EVE/eve/v1/health" 4)" != "000" ] &&
    [ "$(http_code "$DASH/" 4)" != "000" ]
}

# PIDs matching a command line, limited to processes whose cwd is this repo.
# The watchdog must never kill another project's `bun run dev`.
repo_pids() {
  local pattern="$1" pid cwd
  while read -r pid; do
    cwd="$(readlink -f "/proc/$pid/cwd" 2>/dev/null || true)"
    case "$cwd" in
      "$ROOT"|"$ROOT"/*) printf '%s\n' "$pid" ;;
    esac
  done < <(pgrep -f "$pattern" 2>/dev/null || true)
}

dev_pid() {
  repo_pids 'bun run dev' | head -n 1
}

start_dev() {
  local pid pgid i
  pid="$(dev_pid)"
  if [ -n "$pid" ]; then
    pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d ' ')"
    if [ -n "$pgid" ]; then
      kill -TERM -- "-$pgid" 2>/dev/null || true
    else
      kill -TERM "$pid" 2>/dev/null || true
    fi
  fi
  # Children that outlived their turbo parent keep the ports busy. Only this
  # repository's processes are touched.
  local pattern
  for pattern in 'turbo run dev' 'next dev -p 4000' 'nest start --watch' 'eve dev --resume'; do
    while read -r pid; do
      [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null || true
    done < <(repo_pids "$pattern")
  done
  sleep 2
  # 9>&-: the restarted stack must not inherit the watchdog lock, otherwise
  # killing the watchdog leaves the lock held by dev forever.
  setsid nohup bun run dev >>"$DEV_LOG" 2>&1 9>&- </dev/null &
  log "dev restart requested (pid $!)"
  for i in $(seq 1 40); do
    if ports_up; then
      log "dev is up after $((i * 3))s"
      return 0
    fi
    sleep 3
  done
  return 1
}

restart_proxy() {
  log "restarting llm-proxy"
  docker restart llm-proxy >/dev/null 2>&1 || true
  local i
  for i in $(seq 1 12); do
    [ "$(http_code "$PROXY/healthz" 4)" = "200" ] && {
      log "llm-proxy is healthy after $((i * 5))s"
      return 0
    }
    sleep 5
  done
  return 1
}

proxy_answers() {
  local body code
  body="$(curl -sS --max-time 25 "$PROXY/v1/chat/completions" \
    -H 'content-type: application/json' \
    -d "{\"model\":\"$MODEL\",\"messages\":[{\"role\":\"user\",\"content\":\"ping\"}],\"max_tokens\":1}" \
    2>/dev/null)" || true
  code="$(printf '%s' "$body" | grep -c '"choices"' || true)"
  [ "$code" -gt 0 ]
}

first_trace_error() {
  # Only traces written in the last three minutes; older ones were handled.
  find apps/eve/.eve/traces/v1 -name '*.otlp.json' -mmin -3 -print0 2>/dev/null |
    xargs -0 -r grep -l -E 'Invalid credential|API key has expired|AI Gateway received no credentials' 2>/dev/null |
    head -n 1
}

escalate() {
  local signature="$1" details="$2"
  [ "$ESCALATE" = "1" ] || {
    log "escalation disabled: $signature"
    return 0
  }
  local key marker recent prompt
  key="$(printf '%s' "$signature" | sha1sum | cut -c1-12)"
  marker="$STATE_DIR/escalated-$key"
  if [ -f "$marker" ] && [ "$(find "$marker" -mmin -30 2>/dev/null)" ]; then
    log "escalation suppressed for '$signature' (cooldown)"
    return 0
  fi
  recent="$(find "$STATE_DIR" -maxdepth 1 -name 'escalated-*' -mmin -60 2>/dev/null | wc -l)"
  if [ "$recent" -ge 3 ]; then
    log "escalation suppressed for '$signature' (three launches this hour)"
    notify critical "$signature — нужен ремонт, лимит запусков агентов исчерпан"
    return 0
  fi
  touch "$marker"

  prompt="$(printf '%s\n' \
    'Ты — ремонтный агент сторожа проекта CombainTelegram.' \
    "Репозиторий: $ROOT" \
    "Проблема: $signature" \
    "Детали: $details" \
    '' \
    'Контекст: dashboard :4000, API :4001, Eve :4020, llm-proxy :4100 (Docker).' \
    "Персона Алиса: $PERSONA, аккаунт $ACCOUNT, чат $CHAT (@username_dev)." \
    'Dev-лог: /tmp/opencode/dev.log. Журнал сторожа: /tmp/opencode/eve-watch/watch.log и incidents.log.' \
    'Трассы: apps/eve/.eve/traces/v1. БД: packages/database/prisma/dev.db (только чтение).' \
    'HTTP-логи: GET /logs. Очередь: GET /internal/eve/actions (x-eve-token из apps/api/.env).' \
    '' \
    'Последние инциденты сторожа:' \
    "$(tail -n 20 "$INCIDENTS")" \
    '' \
    'Что делать: диагностируй причину, устрани её, проверь результат. Не трогай несвязанные файлы.' \
    'НЕ отправляй сообщения в Telegram от имени Алисы; тестовые ходы только с dryRun:true.' \
    'Если нужен рестарт — перезапусти dev и убедись, что 4001/4020 отвечают.' \
    'В конце дай короткий отчёт: причина, что сделал, чем проверил.' \
  )"

  log "escalating '$signature' to Orca agent"
  notify critical "$signature — запускаю ремонтного агента"
  if "$ORCA" agent launch --agent opencode2 --worktree "path:$ROOT" \
    --surface chat --prompt "$prompt" --json >>"$LOG" 2>&1; then
    log "repair agent launched for '$signature'"
  else
    log "repair agent launch failed for '$signature'"
    notify critical "$signature — не удалось запустить ремонтного агента"
  fi
}

check_ports() {
  ports_up && return 0
  incident "dev stack is down (4000/4001/4020)"
  if start_dev; then
    notify normal "dev поднят автоматически"
    return 0
  fi
  escalate "dev-down" "Стек не поднялся после двух попыток; порты 4000/4001/4020 не отвечают."
  return 1
}

check_proxy() {
  local health
  health="$(http_code "$PROXY/healthz" 5)"
  if [ "$health" != "200" ]; then
    incident "llm-proxy is unhealthy (status $health)"
    if restart_proxy; then
      notify normal "llm-proxy перезапущен"
      return 0
    fi
    escalate "proxy-down" "llm-proxy не отвечает на /healthz после перезапуска."
    return 1
  fi
  return 0
}

check_credentials() {
  local trace base
  trace="$(first_trace_error)"
  [ -n "$trace" ] || return 0
  base="$(grep -m1 '^EVE_LLM_BASE_URL=' apps/eve/.env.local 2>/dev/null | cut -d= -f2- || true)"
  incident "model credential error in $trace"
  if [ "$base" != "$PROXY_BASE" ]; then
    log "pointing Eve back at the local llm-proxy"
    sed -i 's|^EVE_LLM_BASE_URL=.*|EVE_LLM_BASE_URL='"$PROXY_BASE"'|' apps/eve/.env.local
    sed -i 's|^EVE_LLM_API_KEY=.*|EVE_LLM_API_KEY=llm-proxy|' apps/eve/.env.local
    sed -i 's|^EVE_LLM_HEADERS=.*|EVE_LLM_HEADERS=|' apps/eve/.env.local
    if start_dev; then
      notify normal "Eve переключена на llm-proxy"
      return 0
    fi
    escalate "credential-env" "Eve не поднялась после возврата на llm-proxy."
    return 1
  fi
  if proxy_answers; then
    log "credential error is stale: proxy answers"
    return 0
  fi
  escalate "credential-expired" \
    "llm-proxy не получает ответ от OpenCode Go: ключ истёк или сессия сброшена. Нужен повторный вход в OpenCode."
}

check_queue() {
  local pending now id due due_s fired
  pending="$(api_get "/internal/eve/actions?state=pending&limit=100")"
  now="$(date +%s)"
  fired=0
  while IFS=$'\t' read -r id due; do
    [ -n "$id" ] || continue
    [ "$due" != "null" ] || continue
    due_s="$(date -d "$due" +%s 2>/dev/null || echo 0)"
    [ "$due_s" -gt 0 ] || continue
    [ $((now - due_s)) -gt "$OVERDUE_SEC" ] || continue
    log "firing overdue action $id (due $due)"
    if api_post "/internal/eve/actions/$id/fire" >/dev/null; then
      fired=$((fired + 1))
    else
      incident "failed to fire overdue action $id"
    fi
  done < <(printf '%s' "$pending" | jq -r '.actions[]? | [.id, (.dueAt // "null")] | @tsv' 2>/dev/null)

  [ "$fired" -gt 0 ] && notify normal "отправлено просроченных ходов: $fired"
  return 0
}

#
# Re-delivers one missed incoming message to Eve exactly as Nest would have
# done. Only called when `lastHisMessageId` proves no turn consumed it, there
# is no queued action, and it has not been replayed before. The reply still
# goes through the normal turn/apply path; failures fall through to escalation.
replay_message() {
  local message="$1" id="$2" marker row session body response
  marker="$STATE_DIR/replayed-$CHAT-$id"
  [ -f "$marker" ] && return 2
  row="$(node scripts/eve-watch-db.mjs event "$PERSONA" "$ACCOUNT" "$CHAT" 2>/dev/null || echo '{}')"
  session="$(printf '%s' "$row" | jq -r '(.payload // "{}") | fromjson | .sessionId // empty' 2>/dev/null)"
  [ -n "$session" ] || return 1
  body="$(jq -cn \
    --argjson message "$message" \
    --arg personaId "$PERSONA" \
    --arg accountId "$ACCOUNT" \
    --arg chatId "$CHAT" \
    --arg sessionId "$session" \
    --arg eventId "watch-replay-$id" \
    '{ personaId: $personaId, accountId: $accountId, chatId: $chatId,
       threadId: 0, sessionId: $sessionId, allowed: true,
       kind: "message.new", id: $eventId,
       dedupeKey: ("watch.replay:" + $accountId + ":" + $chatId + ":" + ($message.id | tostring)),
       message: $message }')"
  response="$(curl -sS --max-time 30 -X POST "$EVE/eve/v1/nest/events" \
    -H "x-eve-token: $TOKEN" -H 'content-type: application/json' \
    -d "$body" 2>/dev/null || true)"
  if printf '%s' "$response" | grep -q '"ok"'; then
    touch "$marker"
    incident "replayed unanswered message $id to Eve"
    # The replay is already late: fire the queued turn instead of waiting for
    # the persona's natural delay. Poll briefly, the channel enqueues async.
    local pending attempt
    for attempt in 1 2 3 4 5 6; do
      sleep 1
      pending="$(api_get "/internal/eve/actions?state=pending&limit=20&personaId=$PERSONA&accountId=$ACCOUNT&chatId=$CHAT")"
      if [ "$(printf '%s' "$pending" | jq -r '.actions | length' 2>/dev/null || echo 0)" -gt 0 ]; then
        log "firing the replayed turn immediately"
        api_post "/internal/eve/actions/fire" \
          "{\"personaId\":\"$PERSONA\",\"accountId\":\"$ACCOUNT\",\"chatId\":\"$CHAT\",\"threadId\":0}" \
          >/dev/null
        break
      fi
    done
    notify normal "Пропущенное сообщение $id отправлено в Eve повторно"
    return 0
  fi
  log "replay of message $id rejected: ${response:0:200}"
  return 1
}

check_chat() {
  local messages newest id outgoing date kind age state last_his pending
  messages="$(curl -sS --max-time 10 "$API/accounts/$ACCOUNT/chats/$CHAT/messages?limit=5" 2>/dev/null || true)"
  newest="$(printf '%s' "$messages" | jq -c '.messages[0] // empty' 2>/dev/null)"
  [ -n "$newest" ] || return 0
  outgoing="$(printf '%s' "$newest" | jq -r '.outgoing')"
  [ "$outgoing" = "false" ] || return 0
  id="$(printf '%s' "$newest" | jq -r '.id')"
  date="$(printf '%s' "$newest" | jq -r '.date')"
  kind="$(printf '%s' "$newest" | jq -r '.media.kind // "text"')"
  age=$(( $(date +%s) - $(date -d "$date" +%s 2>/dev/null || date +%s) ))
  [ "$age" -gt "$UNANSWERED_SEC" ] || return 0

  pending="$(api_get "/internal/eve/actions?state=pending&limit=100&personaId=$PERSONA&accountId=$ACCOUNT&chatId=$CHAT")"
  if [ "$(printf '%s' "$pending" | jq -r '.actions | length' 2>/dev/null || echo 0)" -gt 0 ]; then
    local queued_id
    queued_id="$(printf '%s' "$pending" | jq -r '[.actions[].payload.messageId // 0] | max // 0' 2>/dev/null || echo 0)"
    # A pending turn for an older message does not cover the newest one: the
    # channel supersedes it on replay, so the fresh burst goes out instead of
    # waiting for a turn that will answer yesterday's text.
    if [ "$queued_id" -ge "$id" ] 2>/dev/null; then
      log "message $id is queued behind pending message $queued_id"
      return 0
    fi
    log "pending turn (message $queued_id) is older than $id; replaying the newest"
  fi

  state="$(node scripts/eve-watch-db.mjs state "$PERSONA" "$ACCOUNT" "$CHAT" 2>/dev/null || echo '{}')"
  last_his="$(printf '%s' "$state" | jq -r '.lastHisMessageId // 0' 2>/dev/null || echo 0)"
  if [ "$last_his" -ge "$id" ] 2>/dev/null; then
    return 0
  fi

  if [ "$age" -le "$REPLAY_MAX_AGE" ]; then
    replay_message "$newest" "$id"
    case $? in
      0) return 0 ;;
      2) log "message $id was already replayed once" ;;
    esac
  fi
  incident "incoming message $id ($kind) has no applied turn for ${age}s (lastHis=$last_his)"
  escalate "unanswered-$id" \
    "Входящее $kind-сообщение $id в чате $CHAT не обработано ${age}s; очередь пуста, Eve жива, повторная доставка не помогла. Проверь trace, событие EveEvent и lastHisMessageId."
}

#
# She sometimes answers "не слышала / скажи словами" about a voice note that
# Nest can transcribe. That is a content bug the port/queue checks cannot see,
# so it gets its own signal: a fresh complaint plus a recent voice note whose
# transcript is non-empty.
check_voice_complaint() {
  local messages reply_id reply_text voice voice_id voice_date voice_age transcript
  messages="$(curl -sS --max-time 10 "$API/accounts/$ACCOUNT/chats/$CHAT/messages?limit=10" 2>/dev/null || true)"
  [ -n "$messages" ] || return 0
  reply_id="$(printf '%s' "$messages" | jq -r '[.messages[] | select(.outgoing == true)][0].id // empty' 2>/dev/null)"
  reply_text="$(printf '%s' "$messages" | jq -r '[.messages[] | select(.outgoing == true)][0].text // empty' 2>/dev/null)"
  [ -n "$reply_id" ] || return 0
  printf '%s' "$reply_text" |
    grep -qiE 'не слыш|не прослуш|не могу слушать|нечем слушать|скажи словами|повтори словами' ||
    return 0

  voice="$(printf '%s' "$messages" | jq -r '
    [.messages[] | select(.outgoing == false)
      | select((.media.kind // "") as $k
          | ["voice", "audio", "video_note"] | index($k))]
    | .[0] | [.id, .date, (.media.kind // "")] | @tsv' 2>/dev/null)"
  [ -n "$voice" ] || return 0
  IFS=$'\t' read -r voice_id voice_date _ <<<"$voice"
  [ -n "$voice_id" ] || return 0
  voice_age=$(( $(date +%s) - $(date -d "$voice_date" +%s 2>/dev/null || date +%s) ))
  [ "$voice_age" -le 7200 ] || return 0

  transcript="$(curl -sS --max-time 30 -X POST \
    -H "x-eve-token: $TOKEN" -H 'content-type: application/json' \
    -d "{\"personaId\":\"$PERSONA\",\"accountId\":\"$ACCOUNT\",\"chatId\":\"$CHAT\",\"messageId\":$voice_id}" \
    "$API/internal/eve/transcribe" 2>/dev/null |
    jq -r '.text // empty' 2>/dev/null || true)"
  if [ -n "$transcript" ]; then
    incident "she says she cannot hear voice $voice_id, but the transcript exists: ${transcript:0:80}"
    escalate "voice-ignored-$voice_id" \
      "Алиса ответила «$reply_text» на голосовое $voice_id, хотя Nest расшифровывает его как «${transcript:0:200}». Проверь, попадает ли расшифровка в контекст хода (history hint / burst)."
  else
    log "voice $voice_id has no transcript; the complaint is honest (STT)"
  fi
}

check_dev_log() {
  local failures
  failures="$(tail -n 80 "$DEV_LOG" 2>/dev/null | grep -o 'failed=[1-9][0-9]*' | tail -n 1 || true)"
  [ -n "$failures" ] || return 0
  incident "delayed queue reported $failures in the last log lines"
  escalate "queue-failures" "Eve delayed tick сообщает $failures; проверь причину повторов в /tmp/opencode/dev.log."
}

tick() {
  if [ -f "$PAUSE_FILE" ]; then
    log "paused; skipping checks"
    return 0
  fi
  local problem=0
  check_proxy || problem=1
  check_ports || problem=1
  check_queue
  check_chat
  check_voice_complaint
  check_credentials
  check_dev_log
  if [ "$problem" -eq 0 ]; then
    log "tick ok ports=up proxy=up"
  fi
}

acquire_lock() {
  exec 9>"$LOCK"
  if ! flock -n 9; then
    echo "eve-watch is already running" >&2
    exit 0
  fi
}

daemon_running() {
  local pid
  while read -r pid; do
    [ "$pid" = "$$" ] && continue
    return 0
  done < <(pgrep -f 'eve-watch\.sh$' 2>/dev/null || true)
  return 1
}

print_status() {
  local daemon=false paused=false pending=0 last_tick last_incident
  local api eve dashboard proxy
  daemon_running && daemon=true
  [ -f "$PAUSE_FILE" ] && paused=true
  pending="$(api_get "/internal/eve/actions?state=pending&limit=200" | jq -r '.actions | length' 2>/dev/null || true)"
  case "$pending" in '' | *[!0-9]*) pending=0 ;; esac
  last_tick="$(grep -E 'tick ok|INCIDENT|paused' "$LOG" 2>/dev/null | tail -n 1 | cut -d' ' -f1)"
  last_incident="$(tail -n 1 "$INCIDENTS" 2>/dev/null)"
  api="$(http_code "$API/health" 3)"
  eve="$(http_code "$EVE/eve/v1/health" 3)"
  dashboard="$(http_code "$DASH/" 3)"
  proxy="$(http_code "$PROXY/healthz" 3)"
  jq -n \
    --argjson daemon "$daemon" \
    --argjson paused "$paused" \
    --argjson pending "$pending" \
    --arg lastTick "${last_tick:-}" \
    --arg lastIncident "${last_incident:-}" \
    --arg api "$api" \
    --arg eve "$eve" \
    --arg dashboard "$dashboard" \
    --arg proxy "$proxy" \
    '{ daemon: $daemon, paused: $paused, pending: $pending,
       lastTick: $lastTick, lastIncident: $lastIncident,
       ports: { api: $api, eve: $eve, dashboard: $dashboard, proxy: $proxy } }'
}

case "${1:-}" in
  --status)
    print_status
    exit 0
    ;;
  --incidents)
    tail -n "${2:-20}" "$INCIDENTS"
    exit 0
    ;;
  --check | --now)
    if daemon_running; then
      touch "$CHECK_FILE"
      log "manual check requested"
      echo '{"queued":true}'
    else
      acquire_lock
      tick
      echo '{"ran":true}'
    fi
    exit 0
    ;;
  --replay)
    messages="$(curl -sS --max-time 10 "$API/accounts/$ACCOUNT/chats/$CHAT/messages?limit=50" 2>/dev/null || true)"
    if [ -n "${2:-}" ]; then
      message="$(printf '%s' "$messages" | jq -c --argjson id "$2" '.messages[] | select(.id == $id)' 2>/dev/null || true)"
    else
      message="$(printf '%s' "$messages" | jq -c '[.messages[] | select(.outgoing == false)][0]' 2>/dev/null || true)"
    fi
    replay_id="$(printf '%s' "$message" | jq -r '.id // empty' 2>/dev/null || true)"
    if [ -z "$replay_id" ] || [ "$replay_id" = "null" ]; then
      echo '{"replayed":false,"reason":"message-not-found"}'
      exit 1
    fi
    replay_message "$message" "$replay_id"
    replay_status=$?
    case "$replay_status" in
      0) echo "{\"replayed\":true,\"messageId\":$replay_id}" ;;
      2) echo "{\"replayed\":false,\"reason\":\"already-replayed\",\"messageId\":$replay_id}" ;;
      *) echo "{\"replayed\":false,\"reason\":\"failed\",\"messageId\":$replay_id}" ;;
    esac
    exit "$replay_status"
    ;;
  --pause)
    touch "$PAUSE_FILE"
    log "paused by user"
    echo '{"paused":true}'
    exit 0
    ;;
  --resume)
    rm -f "$PAUSE_FILE"
    log "resumed by user"
    echo '{"paused":false}'
    exit 0
    ;;
esac

acquire_lock
log "watchdog start pid=$$ root=$ROOT tick=${TICK}s"
trap 'log "watchdog stop pid=$$"' EXIT

if [ "${1:-}" = "--once" ]; then
  tick
  exit 0
fi

while true; do
  rm -f "$CHECK_FILE"
  tick
  # Wake at most two seconds after a manual --check request, otherwise keep
  # the configured interval.
  waited=0
  while [ "$waited" -lt "$TICK" ]; do
    [ -f "$CHECK_FILE" ] && break
    sleep 2
    waited=$((waited + 2))
  done
done
