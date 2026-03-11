#!/usr/bin/env bash
# =============================================================================
# immich-import.sh — Import photos into Immich from Google Photos takeouts
# and/or local folders.
#
# Usage:   bash immich-import.sh
# Config:  immich-import.conf  (in same directory as this script)
#
# Drop Google Photos takeout ZIPs alongside this script, configure folders in
# the config file, and run. Each ZIP and each folder is one phase.
# =============================================================================

set -euo pipefail

# DRY_RUN=1  — pass --dry-run to immich-go (scans + reports, no uploads)
# TEST_NOTIFY=1  — only test notifications then exit (no import)
DRY_RUN="${DRY_RUN:-0}"
TEST_NOTIFY="${TEST_NOTIFY:-0}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/immich-import.conf"
TIMESTAMP="$(date '+%Y%m%d_%H%M%S')"
LOG="$SCRIPT_DIR/immich-import-$TIMESTAMP.log"

LOOP_PID=""
PHASE_LOG=""
PHASE_SUMMARIES=()
UPLOADED_TOTAL=0
DUPLICATES_TOTAL=0
ERRORS_TOTAL=0

# =============================================================================
# Helpers
# =============================================================================

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"
}

# Send a notification via ntfy. Uses stdin piping to avoid ARG_MAX shell limits.
# Message is truncated to 500 chars to prevent ntfy sending it as an attachment.
notify() {
  local message="${1:0:500}"
  local title="${2:-}"
  local headers=(-H "Content-Type: text/plain" -H "Priority: max")
  [[ -n "$title" ]] && headers+=(-H "Title: ${title:0:100}")
  printf '%s' "$message" | curl -sf "${headers[@]}" --data-binary @- \
    "https://ntfy.sh/$NTFY_TOPIC" >> "$LOG" 2>&1 || true
}

# Parse key stats out of an immich-go log file into a compact one-liner.
parse_stats() {
  local logfile="$1"
  local uploaded errors duplicates assets
  uploaded=$(grep -oE 'Uploaded [0-9]+' "$logfile" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo 0)
  errors=$(grep -oE 'Upload errors: [0-9]+' "$logfile" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo 0)
  assets=$(grep -oE 'Assets found: [0-9]+' "$logfile" 2>/dev/null | tail -1 | grep -oE '[0-9]+' || echo 0)
  duplicates=$(grep -E 'server has duplicate' "$logfile" 2>/dev/null | grep -oE ':[[:space:]]+[0-9]+' | grep -oE '[0-9]+' | tail -1 || echo 0)
  echo "assets=$assets uploaded=$uploaded dupes=$duplicates errors=$errors"
}

# =============================================================================
# Pre-flight checks
# =============================================================================

# 1. Config file
if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "ERROR: Config file not found: $CONFIG_FILE" >&2
  echo "Copy immich-import.example.conf to immich-import.conf and fill in values." >&2
  exit 1
fi

# Capture env-var overrides before setting defaults (env > config > default)
_ENV_PROGRESS_INTERVAL="${PROGRESS_INTERVAL:-}"

# Defaults (can be overridden by config)
IMPORT_FOLDERS=()
TAKEOUT_DIR=""
PROGRESS_INTERVAL=1800  # seconds between progress notifications (default 30 min)

# shellcheck source=/dev/null
source "$CONFIG_FILE"

# Re-apply env overrides so PROGRESS_INTERVAL=20 bash script.sh works
[[ -n "$_ENV_PROGRESS_INTERVAL" ]] && PROGRESS_INTERVAL="$_ENV_PROGRESS_INTERVAL"

for var in IMMICH_SERVER IMMICH_API_KEY NTFY_TOPIC; do
  if [[ -z "${!var:-}" ]]; then
    echo "ERROR: $var is not set in $CONFIG_FILE" >&2
    exit 1
  fi
done

log "============================================"
log "🚀 immich-import.sh starting"
log "============================================"
log "Config:  $CONFIG_FILE"
log "Log:     $LOG"

# 2. Check Immich is reachable and API key is valid
log ""
log "🔍 Checking Immich at $IMMICH_SERVER ..."
HTTP_STATUS=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 \
  "$IMMICH_SERVER/api/users/me" \
  -H "x-api-key: $IMMICH_API_KEY" 2>/dev/null || echo "000")
if [[ "$HTTP_STATUS" == "200" ]]; then
  log "✅ Immich is reachable and API key is valid"
elif [[ "$HTTP_STATUS" == "401" ]]; then
  log "❌ Immich reachable but API key is invalid (HTTP 401)"
  notify "❌ Import aborted — invalid Immich API key"
  exit 1
else
  log "❌ Cannot reach Immich at $IMMICH_SERVER (HTTP $HTTP_STATUS)"
  notify "❌ Import aborted — Immich not reachable at $IMMICH_SERVER (HTTP $HTTP_STATUS)"
  exit 1
fi

# 3. Check immich-go
if ! command -v immich-go &>/dev/null; then
  log "❌ immich-go not found in PATH"
  notify "❌ Import aborted — immich-go not installed"
  exit 1
fi
IMMICH_GO_VERSION=$(immich-go --version 2>/dev/null | head -1 | tr -d '\n' || echo "unknown")
log "✅ immich-go found: $IMMICH_GO_VERSION"

# =============================================================================
# Config summary
# =============================================================================

MASKED_KEY="${IMMICH_API_KEY:0:4}****${IMMICH_API_KEY: -4}"
log ""
log "📋 Detected configuration:"
log "   Server:             $IMMICH_SERVER"
log "   API key:            $MASKED_KEY"
log "   ntfy topic:         $NTFY_TOPIC"
log "   Progress interval:  ${PROGRESS_INTERVAL}s"
log "   Takeout dir:        ${TAKEOUT_DIR:-$SCRIPT_DIR}"
if [[ "${#IMPORT_FOLDERS[@]}" -gt 0 ]]; then
  log "   Import folders:     ${#IMPORT_FOLDERS[@]} configured"
  for _folder in "${IMPORT_FOLDERS[@]}"; do
    if [[ -d "$_folder" ]]; then
      log "     ✅ $_folder"
    else
      log "     ❌ $_folder  (NOT FOUND)"
    fi
  done
else
  log "   Import folders:     (none)"
fi
_zip_count=$(find "${TAKEOUT_DIR:-$SCRIPT_DIR}" -maxdepth 1 -name '*.zip' 2>/dev/null | wc -l | tr -d ' ')
log "   Takeout ZIPs found: $_zip_count"
[[ "$DRY_RUN" == "1" ]] && log "   Mode:               ⚠️  DRY RUN (no uploads)"
log ""

# Notification test mode — send a test notification and exit
if [[ "$TEST_NOTIFY" == "1" ]]; then
  log ""
  log "📲 TEST_NOTIFY=1 — sending test notification and exiting"
  notify "🧪 Test notification from immich-import.sh — if you see this, ntfy is working!" "Immich import test"
  log "✅ Test notification sent to ntfy topic: $NTFY_TOPIC"
  exit 0
fi

[[ "$DRY_RUN" == "1" ]] && log "⚠️  DRY_RUN=1 — immich-go will scan but NOT upload"

# =============================================================================
# Build phases
# =============================================================================

declare -a PHASE_TYPES=()
declare -a PHASE_LABELS=()
declare -a PHASE_PATHS=()

# Auto-discover Google Photos takeout ZIPs in TAKEOUT_DIR (default: script dir)
TAKEOUT_DIR="${TAKEOUT_DIR:-$SCRIPT_DIR}"
if [[ -d "$TAKEOUT_DIR" ]]; then
  while IFS= read -r -d '' zip; do
    PHASE_TYPES+=("takeout")
    PHASE_LABELS+=("Takeout: $(basename "$zip")")
    PHASE_PATHS+=("$zip")
  done < <(find "$TAKEOUT_DIR" -maxdepth 1 -name "*.zip" -print0 2>/dev/null | sort -z)
fi

# Configured import folders
if [[ "${#IMPORT_FOLDERS[@]}" -gt 0 ]]; then
  for folder in "${IMPORT_FOLDERS[@]}"; do
    if [[ -d "$folder" ]]; then
      PHASE_TYPES+=("folder")
      PHASE_LABELS+=("Folder: $(basename "$folder")")
      PHASE_PATHS+=("$folder")
    else
      log "⚠️  Skipping — folder not found: $folder"
    fi
  done
fi

TOTAL_PHASES=${#PHASE_TYPES[@]}

if [[ "$TOTAL_PHASES" -eq 0 ]]; then
  log "❌ No takeout ZIPs found in $TAKEOUT_DIR and no IMPORT_FOLDERS configured"
  notify "❌ Import aborted — nothing to import (no ZIPs found, no folders configured)"
  exit 1
fi

log ""
log "📋 $TOTAL_PHASES phase(s) queued:"
PHASE_LIST=""
for i in "${!PHASE_LABELS[@]}"; do
  log "   $((i+1)). ${PHASE_LABELS[$i]}"
  PHASE_LIST+=$'\n'"  $((i+1)). ${PHASE_LABELS[$i]}"
done

# =============================================================================
# Start notification
# =============================================================================

DRY_RUN_NOTE=""
[[ "$DRY_RUN" == "1" ]] && DRY_RUN_NOTE=" (DRY RUN — no uploads)"
notify "🚀 Immich import started — $TOTAL_PHASES phase(s):$PHASE_LIST$DRY_RUN_NOTE"

# =============================================================================
# Progress loop (fires every PROGRESS_INTERVAL seconds)
# =============================================================================

# Tracker file format: "PHASE_NUM|PHASE_TOTAL|PHASE_LABEL|/path/to/log"
# Empty line = between phases.
PHASE_LOG_TRACKER="$(mktemp /tmp/immich-phase-tracker-XXXXXX.txt)"
echo "" > "$PHASE_LOG_TRACKER"

(
  while true; do
    sleep "$PROGRESS_INTERVAL"
    tracker_line=$(cat "$PHASE_LOG_TRACKER" 2>/dev/null || true)
    phase_context=""
    stats=""
    if [[ -n "$tracker_line" ]]; then
      _pnum=$(echo "$tracker_line" | cut -d'|' -f1)
      _ptotal=$(echo "$tracker_line" | cut -d'|' -f2)
      _plabel=$(echo "$tracker_line" | cut -d'|' -f3)
      _plog=$(echo "$tracker_line" | cut -d'|' -f4)
      phase_context="Phase $_pnum/$_ptotal: $_plabel"
      if [[ -f "$_plog" ]]; then
        stats=$(tr -d '\r' < "$_plog" 2>/dev/null \
          | grep -oE 'Immich read [0-9]+%, Assets found: [0-9]+, Upload errors: [0-9]+, Uploaded [0-9]+' \
          | tail -1 || true)
      fi
      [[ -z "$stats" ]] && stats="upload running…"
    else
      phase_context="Between phases"
      stats="standby"
    fi
    printf '%s' "⏳ $phase_context — $stats" \
      | curl -sf -H "Content-Type: text/plain" -H "Priority: default" --data-binary @- \
          "https://ntfy.sh/$NTFY_TOPIC" || true
  done
) &
LOOP_PID=$!

# =============================================================================
# Cleanup on exit
# =============================================================================

cleanup() {
  [[ -n "${PHASE_LOG:-}" && -f "${PHASE_LOG:-}" ]] && rm -f "$PHASE_LOG"
  [[ -f "${PHASE_LOG_TRACKER:-}" ]] && rm -f "$PHASE_LOG_TRACKER"
  if [[ -n "${LOOP_PID:-}" ]]; then
    kill "$LOOP_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# =============================================================================
# Run phases
# =============================================================================

START_TIME=$(date +%s)

for i in "${!PHASE_TYPES[@]}"; do
  PHASE_NUM=$((i + 1))
  PHASE_TYPE="${PHASE_TYPES[$i]}"
  PHASE_LABEL="${PHASE_LABELS[$i]}"
  PHASE_PATH="${PHASE_PATHS[$i]}"
  NEXT_LABEL=""
  [[ $PHASE_NUM -lt $TOTAL_PHASES ]] && NEXT_LABEL="${PHASE_LABELS[$((i + 1))]}"

  log ""
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  log "📦 Phase $PHASE_NUM/$TOTAL_PHASES — $PHASE_LABEL"
  log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  PHASE_LOG="$(mktemp /tmp/immich-phase-XXXXXX.log)"
  echo "${PHASE_NUM}|${TOTAL_PHASES}|${PHASE_LABEL}|${PHASE_LOG}" > "$PHASE_LOG_TRACKER"

  PHASE_START=$(date +%s)

  DRY_RUN_FLAG=""
  [[ "$DRY_RUN" == "1" ]] && DRY_RUN_FLAG="--dry-run"

  if [[ "$PHASE_TYPE" == "takeout" ]]; then
    immich-go upload from-google-photos \
      --server="$IMMICH_SERVER" \
      --api-key="$IMMICH_API_KEY" \
      --on-errors continue \
      --no-ui \
      ${DRY_RUN_FLAG} \
      "$PHASE_PATH" \
      > "$PHASE_LOG" 2>&1 || true
  else
    immich-go upload from-folder \
      --server="$IMMICH_SERVER" \
      --api-key="$IMMICH_API_KEY" \
      --on-errors continue \
      --no-ui \
      ${DRY_RUN_FLAG} \
      "$PHASE_PATH" \
      > "$PHASE_LOG" 2>&1 || true
  fi

  PHASE_END=$(date +%s)
  PHASE_DURATION=$(( (PHASE_END - PHASE_START) / 60 ))

  # Append phase log to main log
  cat "$PHASE_LOG" >> "$LOG"

  # Parse and accumulate stats
  STATS=$(parse_stats "$PHASE_LOG")
  _up=$(echo "$STATS" | grep -oE 'uploaded=[0-9]+' | grep -oE '[0-9]+' || echo 0)
  _dup=$(echo "$STATS" | grep -oE 'dupes=[0-9]+' | grep -oE '[0-9]+' || echo 0)
  _err=$(echo "$STATS" | grep -oE 'errors=[0-9]+' | grep -oE '[0-9]+' || echo 0)
  _assets=$(echo "$STATS" | grep -oE 'assets=[0-9]+' | grep -oE '[0-9]+' || echo 0)
  UPLOADED_TOTAL=$((UPLOADED_TOTAL + _up))
  DUPLICATES_TOTAL=$((DUPLICATES_TOTAL + _dup))
  ERRORS_TOTAL=$((ERRORS_TOTAL + _err))

  PHASE_SUMMARY="Phase $PHASE_NUM/$TOTAL_PHASES — $PHASE_LABEL (${PHASE_DURATION}m): ↑$_up new, $_dup dupes, $_err errors / $_assets assets"
  PHASE_SUMMARIES+=("$PHASE_SUMMARY")

  log "✅ $PHASE_SUMMARY"

  rm -f "$PHASE_LOG"
  PHASE_LOG=""
  echo "" > "$PHASE_LOG_TRACKER"  # clear between phases

  # Phase complete notification
  notify "✅ $PHASE_SUMMARY"

  # Next phase notification
  if [[ -n "$NEXT_LABEL" ]]; then
    notify "▶️  Next — phase $((PHASE_NUM + 1))/$TOTAL_PHASES: $NEXT_LABEL"
  fi
done

# =============================================================================
# Done — final summary + cleanup
# =============================================================================

END_TIME=$(date +%s)
TOTAL_DURATION=$(( (END_TIME - START_TIME) / 60 ))

log ""
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "🎉 All $TOTAL_PHASES phase(s) complete in ${TOTAL_DURATION}m"
log "   ↑ $UPLOADED_TOTAL uploaded | $DUPLICATES_TOTAL dupes | $ERRORS_TOTAL errors"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# Kill the progress loop
LOOP_CLEAN=false
if [[ -n "${LOOP_PID:-}" ]]; then
  if kill "$LOOP_PID" 2>/dev/null; then
    LOOP_CLEAN=true
    log "🧹 Progress notification loop stopped (PID $LOOP_PID)"
  else
    log "⚠️  Progress loop (PID $LOOP_PID) was already gone"
  fi
  LOOP_PID=""
fi

# Build summary (kept under 500 chars)
SUMMARY="🎉 Import done in ${TOTAL_DURATION}m — ↑$UPLOADED_TOTAL new, $DUPLICATES_TOTAL dupes, $ERRORS_TOTAL errors"$'\n'
for s in "${PHASE_SUMMARIES[@]}"; do
  SUMMARY+="$s"$'\n'
done
if $LOOP_CLEAN; then
  SUMMARY+="🧹 Notification loop stopped cleanly"
else
  SUMMARY+="⚠️ Notification loop was already gone"
fi

# Truncate and send
notify "${SUMMARY:0:500}" "Immich import complete"
log "📲 Final summary notification sent"
log "Log file: $LOG"
