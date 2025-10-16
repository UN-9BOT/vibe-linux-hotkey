#!/usr/bin/env bash
set -euo pipefail

# --- конфиг ---
VIBE_BASE="${VIBE_BASE:-http://127.0.0.1:3022}"
TMP_DIR="${TMPDIR:-/tmp}"
PID_FILE="$TMP_DIR/vibe_recorder.pid"
WAV_FILE="$TMP_DIR/vibe_recorder.wav"
RESP_FILE="$TMP_DIR/vibe_transcribe.out"
LOG_FILE="$HOME/vibe.log"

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

ts() { date +"%Y-%m-%d %H:%M:%S%z"; }
log() { printf "[%s] %s\n" "$(ts)" "$*" >> "$LOG_FILE"; }
log_sep() { printf -- "-----------------------------\n" >> "$LOG_FILE"; }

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
  local json
  json=$(
    jq -n \
      --arg p "$wav" \
      --arg l "$LANG" \
      '{
      path: $p,
      lang: $l,
      translate: false,
      verbose: false,
      temperature: 0.0,
      sampling_strategy: "beam_search",
      sampling_bestof_or_beam_size: 5,
      init_prompt: "ничего не добавляй. только то что надиктовал.",
      max_text_ctx: 2048,
      n_threads: 4,
      word_timestamps: false
    }'
  )

  log_sep
  log "REQUEST: POST ${VIBE_BASE}/transcribe"
  log "REQUEST_BODY(JSON): $json"

  if ! curl -sS -m 300 -H "Content-Type: application/json" \
    -d "$json" "$VIBE_BASE/transcribe" > "$RESP_FILE"; then
    log "ERROR: curl to /transcribe failed"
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

  log "TEXT_EXTRACTED: ${text}"
  printf "%s" "$text"
}

paste_clipboard() {
  local text="$1"
  log "PASTE_CLIPBOARD: ${text}"
  if [[ "${XDG_SESSION_TYPE:-wayland}" == "wayland" ]]; then
    printf "%s" "$text" | wl-copy --trim-newline
    wtype -M ctrl v -m ctrl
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

health_check() {
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  local tmp_json="/tmp/vibe_health.$$.$RANDOM.json"
  local code="000" body="" text=""

  # 1) Сервер вообще жив? Пробуем /health, затем /models, затем /docs, затем /
  for path in "/health" "/models" "/docs" "/"; do
    code="$(curl -sS -m 3 -o "$tmp_json" -w '%{http_code}' "$base$path" || echo "000")"
    # считаем «сервер отвечает», если код в диапазоне 200..499 (ошибки 5xx = сервер мёртв/падает)
    if [[ "$code" =~ ^[23][0-9][0-9]$ || "$code" =~ ^4[0-9][0-9]$ ]]; then
      body="$(cat "$tmp_json" 2> /dev/null || true)"
      break
    fi
  done

  if [[ ! "$code" =~ ^[234][0-9][0-9]$ ]]; then
    notify "[Health] ❌ Vibe не отвечает ($base)"
    log "ERROR: health_check — нет ответа от $base (last_http=$code)"
    rm -f "$tmp_json"
    return 1
  fi

  log "OK: health_check — сервер доступен (transcribe http=$code), аудио ок"
  rm -f "$tmp_json"
  return 0
}

load_model() {
  # Требует: переменные VIBE_BASE, MODEL_PATH (или дефолт ниже), GPU_DEVICE (дефолт 0),
  # утилиты: curl, jq; функции: notify, log (как в твоём скрипте).
  local base="${VIBE_BASE:-http://127.0.0.1:3022}"
  local model="${MODEL_PATH:-/home/unbot/.local/share/github.com.thewh1teagle.vibe/ggml-large-v3-turbo.bin}"
  local gpu="${GPU_DEVICE:-0}"
  local tmp="/tmp/vibe_load.$$.$RANDOM.json"
  local payload code body

  if [[ ! -f "$model" ]]; then
    notify "[Load] ❌ Файл модели не найден: $model"
    log "ERROR: load_model — model file not found: $model"
    return 1
  fi

  payload="$(jq -n --arg p "$model" --argjson g "$gpu" '{gpu_device:$g, model_path:$p}')"
  log "LOAD_MODEL REQUEST: POST $base/load"
  log "LOAD_MODEL BODY: $payload"

  code="$(curl -sS -m 300 -H 'Content-Type: application/json' -d "$payload" \
    -o "$tmp" -w '%{http_code}' "$base/load" || echo "000")"
  body="$(cat "$tmp" 2> /dev/null || true)"
  log "LOAD_MODEL RESPONSE($code): $body"

  notify "[Load] ✅ Модель загружена"
  rm -f "$tmp"
  return 0
}

toggle() {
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
