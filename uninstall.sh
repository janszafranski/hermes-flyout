#!/usr/bin/env bash
# uninstall.sh — remove the Hermes flyout (panel, bridge, service, wiring).
#
# Destinations are resolved from the SESSION's environment, the same way
# install.sh resolves them — see tools/xdg-session-paths.sh. An uninstaller
# that guessed ~/.config would leave the real install in place and report
# success, which is the install-to-the-wrong-root bug wearing a hat.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log() { printf '\033[1;36m::\033[0m %s\n' "$*"; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && { echo "Run as your normal user, not root." >&2; exit 1; }

# shellcheck source=tools/xdg-session-paths.sh
. "$SELF/tools/xdg-session-paths.sh"
xdg_session_paths_resolve

# Stop the panel and tray by exact argv. NB: never `pkill -f 'qs -c
# hermes-sidebar'` — that matches a substring of the whole command line, so it
# also kills any shell whose own arguments mention the panel, including the one
# running this. It did exactly that in the sibling repo while this was written.
for proc in /proc/[0-9]*/cmdline; do
  argv="$( { tr '\0' '\036' < "$proc"; } 2>/dev/null )" || continue
  case "$argv" in
    "qs"$'\036'"-c"$'\036'"hermes-sidebar"$'\036') ;;
    *hermes-flyout-tray*) ;;
    *) continue ;;
  esac
  kill "$(basename -- "$(dirname -- "$proc")")" 2>/dev/null || true
done
xdg_session_systemctl_user disable --now hermes-ai-bridge.service || true

log "Removing files"
rm -f "$XDGS_BIN_DIR/hermes-ai-bridge.js" \
      "$XDGS_BIN_DIR/hermes-cli-chat.sh" \
      "$XDGS_BIN_DIR/start-hermes-sidebar.sh" \
      "$XDGS_BIN_DIR/start-hermes-tray.sh" \
      "$XDGS_BIN_DIR/flyout-dictate" \
      "$XDGS_SYSTEMD_USER_DIR/hermes-ai-bridge.service"
rm -rf "$XDGS_CONFIG_HOME/quickshell/hermes-sidebar" \
       "$XDGS_DATA_HOME/hermes-flyout"
rm -f "$XDGS_CONFIG_HOME/autostart/hermes-sidebar.desktop"
xdg_session_systemctl_user daemon-reload || true

# Our own marked blocks, in whichever Lua files they ended up in.
while IFS= read -r lua; do
  log "Removing Hyprland wiring from $lua"
  sed -i '/-- >>> hermes-flyout >>>/,/-- <<< hermes-flyout <<</d' "$lua"
done < <(grep -rlF -e "-- >>> hermes-flyout >>>" "$XDGS_CONFIG_HOME/hypr" \
           --include='*.lua' 2>/dev/null || true)
command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
log "Done."
