#!/usr/bin/env bash
# Daily machine-local maintenance batch for a laptop.
#
# Runs only the per-machine steps of the Mac mini's daily jobs (vis reindex, brew upgrade,
# claude upgrade, stale-session restart, env snapshot, obsidian maintenance).
# Jobs that write to the shared vault or to Things stay on the Mac mini; running them on
# two machines duplicates commits and todos.
#
# Usage:
#   local-daily-batch.sh                   # run once if today's batch is still due
#   local-daily-batch.sh run --force       # run all steps now, ignoring the due checks
#   local-daily-batch.sh run --only <step> # run one step now
#   local-daily-batch.sh retry             # run what is missing today: the whole batch if it
#                                          # has not completed, otherwise only the failed steps
#   local-daily-batch.sh status            # per-step results of today, power source, agent state
#   local-daily-batch.sh install-agent     # LaunchAgent com.msbaek.local-daily-batch
#   local-daily-batch.sh uninstall-agent   # remove the LaunchAgent
#
# Due checks (skipped with --force, --only and retry):
#   - not earlier than DUE_HOUR (04:00)
#   - today's batch has not completed yet
#   - the machine is on AC power
# The agent fires at 04:05 and then every 30 minutes, so a batch missed while the laptop
# was asleep or on battery runs at the first tick after it is awake and on AC power.
# A step that fails is not retried automatically; use status and retry.
#
# Lid closed: launchd cannot wake a sleeping Mac. Pair the agent with a scheduled wake:
#   sudo pmset repeat wakeorpoweron MTWRFSU 04:00:00
set -uo pipefail

# LaunchAgent runs with a minimal PATH.
export PATH="$HOME/.local/bin:$HOME/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

AGENT_LABEL="com.msbaek.local-daily-batch"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
LOG_DIR="$HOME/Library/Logs/local-daily-batch"
STAMP_FILE="$LOG_DIR/last-completed"
LOCK_DIR="$LOG_DIR/.lock"
DUE_HOUR=4
TICK_SEC=1800
TODAY="$(date +%Y-%m-%d)"
LOG_FILE="$LOG_DIR/$TODAY.log"
# One line per step execution: <step> TAB <OK|FAIL|SKIP> TAB <exit code> TAB <HH:MM:SS>
RESULT_FILE="$LOG_DIR/$TODAY.results"

# Execution order. env-snapshot follows brew-upgrade so the dumped Brewfile is current.
STEPS=(vis-reindex brew-upgrade brew-cleanup claude-upgrade cc-restart-stale env-snapshot obsidian-maintenance)

# Sets STEP_LIMIT and STEP_CMD for a step name; returns 1 for an unknown name.
step_def() {
  case "$1" in
    # The Sunday full reindex takes hours; the script holds its own lock.
    vis-reindex)          STEP_LIMIT=8h;  STEP_CMD=("$HOME/git/vault-intelligence/scripts/vis-nightly-reindex.sh") ;;
    brew-upgrade)         STEP_LIMIT=60m; STEP_CMD=(brew upgrade) ;;
    brew-cleanup)         STEP_LIMIT=10m; STEP_CMD=(brew cleanup) ;;
    claude-upgrade)       STEP_LIMIT=10m; STEP_CMD=(claude upgrade) ;;
    cc-restart-stale)     STEP_LIMIT=10m; STEP_CMD=("$HOME/.claude/bin/cc-restart-stale.py") ;;
    env-snapshot)         STEP_LIMIT=10m; STEP_CMD=("$HOME/bin/env-snapshot.sh") ;;
    obsidian-maintenance) STEP_LIMIT=10m; STEP_CMD=("$HOME/bin/daily-obsidian-maintenance.sh") ;;
    *) return 1 ;;
  esac
}

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"; }

on_ac_power() { pmset -g batt | head -1 | grep -q "AC Power"; }

completed_today() { [[ "$(cat "$STAMP_FILE" 2>/dev/null)" == "$TODAY" ]]; }

# Prints the reason the batch is not due, or nothing when it is due.
not_due_reason() {
  if (( 10#$(date +%H) < DUE_HOUR )); then
    echo "before ${DUE_HOUR}:00"
  elif completed_today; then
    echo "already completed today"
  elif ! on_ac_power; then
    echo "on battery"
  fi
}

# Prints the latest result line of a step today, or nothing when it has not run.
last_result() {
  [[ -f "$RESULT_FILE" ]] || return 0
  awk -F'\t' -v n="$1" '$1 == n { line = $0 } END { if (line != "") print line }' "$RESULT_FILE"
}

# mkdir is atomic. A lock whose owner process is gone is stale.
acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ >"$LOCK_DIR/pid"
    return 0
  fi
  local pid
  pid="$(cat "$LOCK_DIR/pid" 2>/dev/null)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    return 1
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" 2>/dev/null && echo $$ >"$LOCK_DIR/pid"
}

# A wake from sleep can precede network availability by several seconds.
wait_for_network() {
  local i
  for i in $(seq 1 12); do
    curl -s -o /dev/null --max-time 5 https://github.com && return 0
    sleep 5
  done
  return 1
}

record() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$(date +%H:%M:%S)" >>"$RESULT_FILE"; }

# A failing step is logged and recorded; it does not stop the batch.
run_step() {
  local name="$1" rc
  step_def "$name" || { log "ERROR: unknown step: $name"; return 2; }
  log "--- $name ---"
  if ! command -v "${STEP_CMD[0]}" >/dev/null 2>&1; then
    log "SKIP: $name (${STEP_CMD[0]} not found)"
    record "$name" SKIP -
    return 0
  fi
  timeout "$STEP_LIMIT" "${STEP_CMD[@]}" >>"$LOG_FILE" 2>&1
  rc=$?
  if (( rc == 0 )); then
    log "OK: $name"
    record "$name" OK 0
  else
    log "WARNING: $name failed (exit code: $rc)"
    record "$name" FAIL "$rc"
  fi
  return "$rc"
}

# run_steps <label> <step...>
run_steps() {
  local label="$1" name failed=()
  shift
  find "$LOG_DIR" \( -name "*.log" -o -name "*.results" \) -mtime +14 -delete 2>/dev/null
  log "=== local-daily-batch $label start (power: $(pmset -g batt | head -1)) ==="
  wait_for_network || log "WARNING: network not reachable, continuing"
  for name in "$@"; do
    run_step "$name" || failed+=("$name")
  done
  if (( ${#failed[@]} )); then
    log "=== local-daily-batch $label end (failed: ${failed[*]}) ==="
    return 1
  fi
  log "=== local-daily-batch $label end (all steps ok) ==="
}

# Takes the lock and holds a sleep assertion for the lifetime of this process.
begin_run() {
  mkdir -p "$LOG_DIR"
  if ! acquire_lock; then
    echo "another run is in progress"
    exit 0
  fi
  trap 'rm -rf "$LOCK_DIR"' EXIT
  # -i blocks idle sleep, -s blocks system sleep while on AC power.
  caffeinate -i -s -w $$ &
}

run_all() {
  begin_run
  run_steps "full" "${STEPS[@]}"
  local rc=$?
  # Completion means every step was attempted; failed steps are left to `retry`.
  echo "$TODAY" >"$STAMP_FILE"
  return "$rc"
}

show_status() {
  local name line state rc at reason
  echo "date           : $TODAY"
  echo "batch          : $(completed_today && echo "completed today" || echo "not completed (last: $(cat "$STAMP_FILE" 2>/dev/null || echo never))")"
  echo "first start    : $(grep -m1 'local-daily-batch .* start' "$LOG_FILE" 2>/dev/null | cut -c2-20 || true)"
  echo "steps          :"
  for name in "${STEPS[@]}"; do
    line="$(last_result "$name")"
    if [[ -z "$line" ]]; then
      printf '  %-22s %s\n' "$name" "NOT RUN"
    else
      IFS=$'\t' read -r _ state rc at <<<"$line"
      printf '  %-22s %-5s exit=%-3s %s\n' "$name" "$state" "$rc" "$at"
    fi
  done
  reason="$(not_due_reason)"
  echo "power          : $(pmset -g batt | head -1)"
  echo "auto run       : $([[ -z "$reason" ]] && echo "due at the next tick" || echo "not due ($reason)")"
  echo "agent          : $(launchctl list | grep "$AGENT_LABEL" || echo "not loaded")"
  echo "scheduled wake : $(pmset -g sched | grep -i 'wakepoweron\|wakeorpoweron' | tr -s ' ' || true)"
  echo "log            : $LOG_FILE"
}

cmd="${1:-run}"
case "$cmd" in
  run)
    case "${2:-}" in
      --only)
        step_def "${3:-}" || { echo "unknown step: ${3:-} (steps: ${STEPS[*]})" >&2; exit 2; }
        begin_run
        run_steps "only" "$3"
        ;;
      --force)
        run_all
        ;;
      "")
        reason="$(not_due_reason)"
        # Printed only on a terminal: this branch runs on every 30-minute tick.
        if [[ -n "$reason" ]]; then
          [[ -t 1 ]] && echo "not due: $reason"
          exit 0
        fi
        run_all
        ;;
      *)
        echo "unknown option: $2" >&2
        exit 2
        ;;
    esac
    ;;
  retry)
    if ! completed_today; then
      echo "batch has not completed today: running all steps"
      run_all
      exit $?
    fi
    todo=()
    for name in "${STEPS[@]}"; do
      case "$(last_result "$name" | cut -f2)" in
        OK|SKIP) ;;
        *) todo+=("$name") ;;
      esac
    done
    if (( ${#todo[@]} == 0 )); then
      echo "nothing to retry"
      exit 0
    fi
    echo "retrying: ${todo[*]}"
    begin_run
    run_steps "retry" "${todo[@]}"
    ;;
  status)
    show_status
    ;;
  install-agent)
    # The plist is a real file, not a stow symlink: launchd may skip symlinked plists at login.
    mkdir -p "$(dirname "$AGENT_PLIST")" "$LOG_DIR"
    cat >"$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/bin/local-daily-batch.sh</string><string>run</string></array>
  <key>StartCalendarInterval</key><dict>
    <key>Hour</key><integer>$DUE_HOUR</integer>
    <key>Minute</key><integer>5</integer>
  </dict>
  <key>StartInterval</key><integer>$TICK_SEC</integer>
  <key>StandardOutPath</key><string>$LOG_DIR/launchd.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/launchd.log</string>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
    echo "local-daily-batch: agent installed ($AGENT_PLIST)"
    echo "lid-closed runs also need: sudo pmset repeat wakeorpoweron MTWRFSU 04:00:00"
    ;;
  uninstall-agent)
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    rm -f "$AGENT_PLIST"
    echo "local-daily-batch: agent removed"
    ;;
  -h|--help|help)
    sed -n '2,29p' "$0"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 2
    ;;
esac
