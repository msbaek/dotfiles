#!/usr/bin/env bash
# Manage the Ovis server (herdr-core runtime) installed at ~/.local/share/ovis/app.
#
# Usage:
#   restart-ovis.sh            # stop + start + status (default)
#   restart-ovis.sh restart
#   restart-ovis.sh start|stop|status|pair|link|phone|phone-setup   # passthrough to plugin.ts
#   restart-ovis.sh install-agent     # start Ovis at login (LaunchAgent sh.ovis.server)
#   restart-ovis.sh uninstall-agent   # remove the login agent
#   restart-ovis.sh restart-if-stale  # restart only when the running server's bun binary differs from the current bun
#   restart-ovis.sh install-bun-watch # restart Ovis after brew upgrades bun (LaunchAgent sh.ovis.bun-watch)
#   restart-ovis.sh uninstall-bun-watch
#
# The env values below must stay identical to the ones used at install time:
# server.pid lives under HERDR_PLUGIN_STATE_DIR, so any drift makes `stop` miss the running server.
set -euo pipefail

OVIS_APP_DIR="${OVIS_APP_DIR:-$HOME/.local/share/ovis/app}"
export HERDR_PLUGIN_CONFIG_DIR="${HERDR_PLUGIN_CONFIG_DIR:-$HOME/.config/ovis}"
export HERDR_PLUGIN_STATE_DIR="${HERDR_PLUGIN_STATE_DIR:-$HOME/.local/state/ovis}"

# Non-interactive callers (Alfred, LaunchAgent, herdr actions) may not have Homebrew on PATH.
if ! command -v bun >/dev/null 2>&1; then
  PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
fi
if ! command -v bun >/dev/null 2>&1; then
  echo "restart-ovis: bun not found on PATH" >&2
  exit 127
fi

if [[ ! -f "$OVIS_APP_DIR/scripts/plugin.ts" ]]; then
  echo "restart-ovis: $OVIS_APP_DIR/scripts/plugin.ts not found (set OVIS_APP_DIR)" >&2
  exit 1
fi
cd "$OVIS_APP_DIR"

plugin() { bun scripts/plugin.ts "$@"; }

AGENT_LABEL="sh.ovis.server"
AGENT_PLIST="$HOME/Library/LaunchAgents/$AGENT_LABEL.plist"
BUN_WATCH_LABEL="sh.ovis.bun-watch"
BUN_WATCH_PLIST="$HOME/Library/LaunchAgents/$BUN_WATCH_LABEL.plist"
BUN_CELLAR_DIR="/opt/homebrew/Cellar/bun"

cmd="${1:-restart}"
case "$cmd" in
  restart)
    # `stop` exits 0 when Ovis is not running, non-zero only when it failed to stop.
    plugin stop
    # `start` waits for /api/health itself and exits non-zero if the server never answers.
    plugin start
    plugin status
    ;;
  install-agent)
    # Register a LaunchAgent that runs `restart-ovis.sh start` at login (same shape as Ovis install.sh).
    # The plist is a real file, not a stow symlink: launchd may skip symlinked plists at login.
    mkdir -p "$(dirname "$AGENT_PLIST")" "$HOME/Library/Logs/Ovis"
    cat >"$AGENT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$AGENT_LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/bin/restart-ovis.sh</string><string>start</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <key>RunAtLoad</key><true/>
  <!-- the server that start leaves running must survive the start process exiting -->
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/Ovis/start.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/Ovis/start.log</string>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST"
    echo "restart-ovis: Ovis starts at login ($AGENT_PLIST)"
    ;;
  uninstall-agent)
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" >/dev/null 2>&1 || true
    rm -f "$AGENT_PLIST"
    echo "restart-ovis: login agent removed (the running server is left as is)"
    ;;
  restart-if-stale)
    # The server spawns children with process.execPath (a versioned Cellar path).
    # After brew upgrade removes that version, Ovis updates fail with ENOENT until the server restarts.
    # Wait so brew can finish linking the new version before the paths are compared.
    sleep "${OVIS_BUN_SETTLE_SECONDS:-30}"
    current_bun="$(readlink -f "$(command -v bun)")"
    running_bun="$(ps -axo command= | awk '!found && $2 ~ /\/server\/managed\.ts$/ {print $1; found=1}')"
    if [[ -z "$running_bun" ]]; then
      echo "restart-if-stale: $(date '+%F %T') Ovis not running, nothing to do"
      exit 0
    fi
    if [[ "$running_bun" == "$current_bun" ]]; then
      echo "restart-if-stale: $(date '+%F %T') Ovis already on $current_bun"
      exit 0
    fi
    echo "restart-if-stale: $(date '+%F %T') $running_bun -> $current_bun, restarting"
    plugin stop
    plugin start
    plugin status
    ;;
  install-bun-watch)
    # launchd runs restart-if-stale whenever the bun Cellar directory changes (install or cleanup of a version).
    mkdir -p "$(dirname "$BUN_WATCH_PLIST")" "$HOME/Library/Logs/Ovis"
    cat >"$BUN_WATCH_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$BUN_WATCH_LABEL</string>
  <key>ProgramArguments</key><array><string>/bin/bash</string><string>$HOME/bin/restart-ovis.sh</string><string>restart-if-stale</string></array>
  <key>WatchPaths</key><array><string>$BUN_CELLAR_DIR</string></array>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$HOME/.local/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
  </dict>
  <!-- the restarted server must survive this job exiting -->
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/Ovis/bun-watch.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/Ovis/bun-watch.log</string>
</dict>
</plist>
EOF
    launchctl bootout "gui/$(id -u)/$BUN_WATCH_LABEL" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$BUN_WATCH_PLIST"
    echo "restart-ovis: Ovis restarts after bun upgrades ($BUN_WATCH_PLIST)"
    ;;
  uninstall-bun-watch)
    launchctl bootout "gui/$(id -u)/$BUN_WATCH_LABEL" >/dev/null 2>&1 || true
    rm -f "$BUN_WATCH_PLIST"
    echo "restart-ovis: bun watch agent removed"
    ;;
  -h|--help|help)
    sed -n '2,13p' "$0"
    ;;
  *)
    exec bun scripts/plugin.ts "$@"
    ;;
esac
