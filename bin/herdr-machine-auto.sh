#!/usr/bin/env bash
# Enable or disable saved herdr SSH machines by reachability.
#
# A machine whose SSH port does not answer (e.g. a home Mac from the office network) is
# disabled so herdr stops retrying the connection; it is enabled again once the port answers.
#
# Usage:
#   herdr-machine-auto.sh                   # check every saved machine once and switch as needed
#   herdr-machine-auto.sh status            # show reachability and enabled state, change nothing
#   herdr-machine-auto.sh install-agent     # LaunchAgent com.msbaek.herdr-machine-auto
#   herdr-machine-auto.sh uninstall-agent   # remove the LaunchAgent
#
# The agent runs on network changes (resolv.conf is rewritten) and every 5 minutes.
# Reachability is a TCP connect to the SSH port, not the Wi-Fi name: reading the SSID needs
# the Location permission on macOS.
set -uo pipefail

# LaunchAgent runs with a minimal PATH.
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

AGENT_LABEL="com.msbaek.herdr-machine-auto"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
LOG_DIR="$HOME/Library/Logs/herdr-machine-auto"
LOG_FILE="$LOG_DIR/switch.log"
CONNECT_TIMEOUT_SEC=3
# A machine is disabled only after this many consecutive failed connects, so a short
# drop or slow mDNS resolution right after a network change does not disable it.
DISABLE_ATTEMPTS=3

# Prints one line per saved machine: <id> TAB <label> TAB <ssh target> TAB <true|false>
machines() {
  herdr machine list --json 2>/dev/null |
    jq -r '.[] | [.id, .label, .target, (.enabled | tostring)] | @tsv'
}

# target is [user@]host[:port]
reachable() {
  local hostport="${1#*@}" host port
  host="${hostport%%:*}"
  port=22
  [[ "$hostport" == *:* ]] && port="${hostport##*:}"
  nc -z -G "$CONNECT_TIMEOUT_SEC" "$host" "$port" >/dev/null 2>&1
}

unreachable_for_sure() {
  local i
  for i in $(seq 1 "$DISABLE_ATTEMPTS"); do
    reachable "$1" && return 1
    sleep 2
  done
  return 0
}

log() {
  mkdir -p "$LOG_DIR"
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

cmd="${1:-run}"
case "$cmd" in
  run)
    while IFS=$'\t' read -r id label target enabled; do
      if [[ "$enabled" == "true" ]]; then
        if unreachable_for_sure "$target"; then
          herdr machine disable "$id" >/dev/null 2>&1 &&
            log "disabled $label ($target unreachable)" ||
            log "ERROR: could not disable $label"
        fi
      elif reachable "$target"; then
        herdr machine enable "$id" >/dev/null 2>&1 &&
          log "enabled $label ($target reachable)" ||
          log "ERROR: could not enable $label"
      fi
    done < <(machines)
    ;;
  status)
    while IFS=$'\t' read -r id label target enabled; do
      printf '%-24s enabled=%-5s %s\n' "$label" "$enabled" \
        "$(reachable "$target" && echo reachable || echo unreachable)"
    done < <(machines)
    echo "agent: $(launchctl list | grep "$AGENT_LABEL" || echo "not loaded")"
    echo "log  : $LOG_FILE"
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
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/bin/herdr-machine-auto.sh</string><string>run</string></array>
  <key>WatchPaths</key><array><string>/private/var/run/resolv.conf</string></array>
  <key>StartInterval</key><integer>300</integer>
  <key>RunAtLoad</key><true/>
  <key>StandardOutPath</key><string>$LOG_DIR/launchd.log</string>
  <key>StandardErrorPath</key><string>$LOG_DIR/launchd.log</string>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
    echo "herdr-machine-auto: agent installed ($AGENT_PLIST)"
    ;;
  uninstall-agent)
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    rm -f "$AGENT_PLIST"
    echo "herdr-machine-auto: agent removed"
    ;;
  -h|--help|help)
    sed -n '2,16p' "$0"
    ;;
  *)
    echo "unknown command: $cmd" >&2
    exit 2
    ;;
esac
