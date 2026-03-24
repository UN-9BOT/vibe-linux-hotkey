#!/usr/bin/env bash
set -euo pipefail

# --- конфиг ---
VIBE_BASE="${VIBE_BASE:-http://127.0.0.1:3022}"
TMP_DIR="${TMPDIR:-/tmp}"
PID_FILE="$TMP_DIR/vibe_recorder.pid"
WAV_FILE="$TMP_DIR/vibe_recorder.wav"
RESP_FILE="$TMP_DIR/vibe_transcribe.out"
LOG_FILE="$HOME/vibe.log"
VIBE_SERVER_WAIT="${VIBE_SERVER_WAIT:-3}"
PROBE_LAST_HTTP_CODE="000"

RATE=16000
LANG="ru"

# --- утилиты ---
need() { command -v "$1" > /dev/null 2>&1 || {
  echo "Missing: $1" >&2
  exit 1
}; }
need ffmpeg
need curl
need jq
if [[ "${XDG_SESSION_TYPE:-wayland}" == "wayland" ]]; then
  need wl-copy
  need wtype
else
  need xclip
  need xdotool
fi
NOTIFY_SEND="$(command -v notify-send || true)"

if [[ -z "${VIBE_BIN:-}" ]]; then
  VIBE_BIN="sona"
fi

ts() { date +"%Y-%m-%d %H:%M:%S%z"; }
log() { printf "[%s] %s\n" "$(ts)" "$*" >> "$LOG_FILE"; }
log_sep() { printf -- "-----------------------------\n" >> "$LOG_FILE"; }

base_host() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  base="${base#*://}"
  base="${base%%/*}"
  printf "%s" "${base%%:*}"
}

base_port() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  base="${base#*://}"
  base="${base%%/*}"
  if [[ "$base" == *:* ]]; then
    printf "%s" "${base##*:}"
  else
    printf "80"
  fi
}

notify() {
  log "NOTICE: $1"
  if [[ -n "$NOTIFY_SEND" ]]; then
    "$NOTIFY_SEND" "🎙️(Vibe)-> " "$1" || true
  else
    echo "(Vibe) $1"
  fi
}

is_running() {
  [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2> /dev/null
}

start_record() {
  if is_running; then
    stop_record
  fi
  rm -f "$WAV_FILE"
  log "START_RECORD: ffmpeg from pulse → $WAV_FILE (ar=$RATE)"
  ffmpeg -hide_banner -loglevel error \
    -f pulse -i default -ac 1 -ar "$RATE" \
    -af "highpass=f=100,lowpass=f=3800,afftdn" \
    "$WAV_FILE" &
  echo $! > "$PID_FILE"
  notify "[Start]"
}

transcribe() {
  local wav="$1"
  local prompt="Точная транскрипция без добавлений. Не вставляй титры/кредиты/имена/ссылки. Output only the requested content. No introductions, explanations, or commentary."

  log_sep
  log "REQUEST: POST ${VIBE_BASE}/v1/audio/transcriptions"
  if ! curl -sS -m 300 \
    -F "file=@${wav}" \
    -F "language=${LANG}" \
    -F "translate=false" \
    -F "temperature=0" \
    -F "sampling_strategy=beam_search" \
    -F "beam_size=5" \
    -F "max_text_ctx=2048" \
    -F "n_threads=4" \
    -F "word_timestamps=false" \
    -F "stream=false" \
    -F "response_format=json" \
    -F "prompt=${prompt}" \
    "${VIBE_BASE}/v1/audio/transcriptions" > "$RESP_FILE"; then
    log "ERROR: curl to /v1/audio/transcriptions failed"
    notify "[Error] request"
    return 1
  fi

  log "RESPONSE_RAW:"
  sed -e 's/\r$//' "$RESP_FILE" >> "$LOG_FILE"
  printf "\n" >> "$LOG_FILE"

  local text=""
  if jq -e '.segments' "$RESP_FILE" > /dev/null 2>&1; then
    # Склейка сегментов
    text=$(jq -r '.segments[].text' "$RESP_FILE" | tr '\n' ' ')
  else
    text=$(jq -r '.text // .result // .transcription // empty' "$RESP_FILE" 2> /dev/null || true)
    [[ -z "$text" ]] && text="$(jq -r '..|strings?|select(length<20000)' "$RESP_FILE" 2> /dev/null | head -n1 || true)"
  fi

  # Трим пробелы и несловарные повторы «э/м»
  text="$(printf "%s" "$text" | tr -d '\r' \
    | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s/\b(э+|м+|а+)\b[[:space:]]*/ /gi; s/[[:space:]]{2,}/ /g')"

  # Удаление артефактов транскрипции (титры, кредиты, имена редакторов)
  text="$(printf "%s" "$text" | sed -E \
    -e 's/[Рр]едактор[[:space:]]+субтитров[^.]*\.?//g' \
    -e 's/[Кк]орректор[^.]*\.?//g' \
    -e 's/[Сс]убтитры[[:space:]]+создавал[^.]*\.?//g' \
    -e 's/[АA]\.[[:space:]]*[СSS][^[:space:]]*//g' \
    -e 's/[АA]\.[[:space:]]*[ЕE][^[:space:]]*//g' \
    -e 's/[Dd]ima[Tt]orzok//g' \
    -e 's/\\D0[СS][^[:space:]]*//g' \
    -e 's/\\D0[ЕE][^[:space:]]*//g' \
    -e 's/[[:space:]]{2,}/ /g' \
    -e 's/^[[:space:]]+|[[:space:]]+$//g')"

  log "TEXT_EXTRACTED: ${text}"
  printf "%s" "$text"
}

paste_clipboard() {
  local text="$1"
  log "PASTE_CLIPBOARD: ${text}"
  if [[ "${XDG_SESSION_TYPE:-wayland}" == "wayland" ]]; then
    printf "%s" "$text" | wl-copy --trim-newline
    wtype -M ctrl -M shift v -m shift -m ctrl
  else
    printf "%s" "$text" | xclip -selection clipboard
    xdotool key --clearmodifiers ctrl+v
  fi
}

stop_record() {
  if ! is_running; then
    log "ERROR: stop_record called but no PID"
    notify "[Error] stop_record"
    return 1
  fi
  local pid
  pid="$(cat "$PID_FILE")"
  log "STOP_RECORD: sending SIGINT to ffmpeg pid=$pid"
  kill -INT "$pid" 2> /dev/null || true
  for _ in {1..10}; do
    kill -0 "$pid" 2> /dev/null || break
    sleep 0.2
  done
  if kill -0 "$pid" 2> /dev/null; then
    log "STOP_RECORD: SIGKILL to pid=$pid"
    kill -KILL "$pid" 2> /dev/null || true
  fi
  rm -f "$PID_FILE"
  notify "[Transcribe]"

  if [[ ! -s "$WAV_FILE" ]]; then
    log "ERROR: empty wav file"
    notify "[Empty wav]"
    return 1
  fi

  local text=""
  text="$(transcribe "$WAV_FILE" || true)"
  if [[ -z "$text" ]]; then
    log "WARN: empty transcription"
    notify "[Empty]"
    return 1
  fi

  paste_clipboard "$text"
  notify "✅ ${text:0:60}…"
  rm -f "$WAV_FILE" "$RESP_FILE" 2> /dev/null || true
}

probe_server() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  local code="000"

  PROBE_LAST_HTTP_CODE="000"
  for path in "/health" "/ready" "/v1/models" "/models" "/docs" "/" "/openapi.json"; do
    code="$(curl -sS -m 3 -o /dev/null -w '%{http_code}' "$base$path" || echo "000")"
    if [[ "$code" =~ ^[23][0-9][0-9]$ || "$code" =~ ^4[0-9][0-9]$ ]]; then
      PROBE_LAST_HTTP_CODE="$code"
      return 0
    fi
  done

  PROBE_LAST_HTTP_CODE="$code"
  return 1
}

health_check() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"

  if probe_server; then
    log "OK: health_check — сервер доступен (http=$PROBE_LAST_HTTP_CODE)"
    return 0
  fi

  notify "[Health] ❌ Vibe не отвечает ($base)"
  log "ERROR: health_check — нет ответа от $base (last_http=$PROBE_LAST_HTTP_CODE)"
  return 1
}

load_model() {
  # Требует: переменные VIBE_BASE, MODEL_PATH (или дефолт ниже),
  # утилиты: curl, jq; функции: notify, log.
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  local model="${MODEL_PATH:-/home/unbot/.local/share/github.com.thewh1teagle.vibe/ggml-large-v3-turbo.bin}"
  local tmp="/tmp/vibe_load.$$.$RANDOM.json"
  local payload code body

  if [[ ! -f "$model" ]]; then
    notify "[Load] ❌ Файл модели не найден: $model"
    log "ERROR: load_model — model file not found: $model"
    return 1
  fi

  payload="$(jq -n --arg p "$model" '{path:$p}')"
  log "LOAD_MODEL REQUEST: POST $base/v1/models/load"
  log "LOAD_MODEL BODY: $payload"

  code="$(curl -sS -m 300 -H 'Content-Type: application/json' -d "$payload" \
    -o "$tmp" -w '%{http_code}' "$base/v1/models/load" || echo "000")"
  body="$(cat "$tmp" 2> /dev/null || true)"
  log "LOAD_MODEL RESPONSE($code): $body"

  if [[ ! "$code" =~ ^2[0-9][0-9]$ ]]; then
    notify "[Load] ❌ Ошибка загрузки модели ($code)"
    rm -f "$tmp"
    return 1
  fi

  notify "[Load] ✅ Модель загружена"
  rm -f "$tmp"
  return 0
}

start_server_attempt() {
  local wait="$1"
  shift
  local args=("$@")

  log "START_SERVER: $VIBE_BIN ${args[*]}"
  "$VIBE_BIN" "${args[@]}" >> "$LOG_FILE" 2>&1 &
  local pid=$!
  log "START_SERVER_PID: $pid (wait ${wait}s)"
  sleep "$wait"

  if probe_server; then
    log "OK: ensure_vibe_server — сервер поднят (http=$PROBE_LAST_HTTP_CODE)"
    return 0
  fi

  if kill -0 "$pid" 2> /dev/null; then
    kill "$pid" 2> /dev/null || true
  fi
  wait "$pid" 2> /dev/null || true
  return 1
}

ensure_vibe_server() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"

  if probe_server; then
    log "INFO: ensure_vibe_server — сервер уже запущен (http=$PROBE_LAST_HTTP_CODE)"
    return 0
  fi

  if ! command -v "$VIBE_BIN" > /dev/null 2>&1; then
    notify "[Health] ❌ Команда не найдена: $VIBE_BIN"
    log "ERROR: ensure_vibe_server — бинарник не найден: $VIBE_BIN"
    return 1
  fi

  local wait="$VIBE_SERVER_WAIT"
  local args=()
  if [[ -n "${VIBE_SERVER_ARGS:-}" ]]; then
    read -r -a args <<< "$VIBE_SERVER_ARGS"
  else
    args=(serve --host "$(base_host)" --port "$(base_port)")
  fi
  if [[ "${#args[@]}" -gt 0 ]] && start_server_attempt "$wait" "${args[@]}"; then
    return 0
  fi

  notify "[Health] ❌ Vibe не поднялся ($base)"
  log "ERROR: ensure_vibe_server — сервер не откликнулся (last_http=$PROBE_LAST_HTTP_CODE)"
  return 1
}

toggle() {
  ensure_vibe_server || exit 1

  if ! health_check; then
    exit 1
  fi
  load_model || exit 1

  if is_running; then
    stop_record
  else
    start_record
  fi
}

toggle
