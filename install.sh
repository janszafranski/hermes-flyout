#!/usr/bin/env bash
# install.sh — install the Hermes flyout: a pinnable Quickshell side panel
# (qs -c hermes-sidebar) that chats with the Hermes agent via a local
# OpenAI-compatible bridge (127.0.0.1:8788). Run as your normal user.
#
#   ./install.sh            install or upgrade
#   ./install.sh --check    report whether the install matches this checkout
#                           AND whether it is where your session will find it
#   ./install.sh --where    print the destinations and where each came from
#
# Destinations are resolved from the SESSION's environment, not this shell's —
# see tools/xdg-session-paths.sh for why that distinction is load-bearing.
set -euo pipefail
SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
log()  { printf '\033[1;36m::\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31mxx\033[0m %s\n' "$*" >&2; exit 1; }
[[ ${EUID:-$(id -u)} -eq 0 ]] && die "Run as your normal user, not root."

CHECK=0
WHERE=0
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=1 ;;
    --where) WHERE=1 ;;
    -h|--help) sed -n '2,12p' "${BASH_SOURCE[0]}"; exit 0 ;;
    *) die "unknown option: $arg" ;;
  esac
done

# A reference build (--check) runs this same script into a throwaway tree. It
# must not touch the real session: no service enable, no hyprctl reload, no
# panel launch, no migration of the user's real config.
REFERENCE="${HERMES_FLYOUT_REFERENCE_BUILD:-}"

# shellcheck source=tools/xdg-session-paths.sh
. "$SELF/tools/xdg-session-paths.sh"
xdg_session_paths_resolve

BIN_DIR="$XDGS_BIN_DIR"
QS_DIR="$XDGS_CONFIG_HOME/quickshell/hermes-sidebar"
# The user manager's own unit directory, which is NOT
# $XDGS_CONFIG_HOME/systemd/user: systemd --user starts at login, before the
# session sets XDG_CONFIG_HOME, so its unit search path never moves with it.
UNIT_DIR="$XDGS_SYSTEMD_USER_DIR"
TRAY_DIR="$XDGS_DATA_HOME/hermes-flyout/tray"
AUTOSTART_DIR="$XDGS_CONFIG_HOME/autostart"
HYPR_DIR="$XDGS_CONFIG_HOME/hypr"

if [[ "$WHERE" == 1 ]]; then
  echo "Hermes flyout destinations:"
  xdg_session_paths_report
  echo
  printf '  %-14s %s\n' 'panel'   "$QS_DIR"
  printf '  %-14s %s\n' 'service' "$UNIT_DIR/hermes-ai-bridge.service"
  printf '  %-14s %s\n' 'tray'    "$TRAY_DIR"
  printf '  %-14s %s\n' 'hypr'    "$HYPR_DIR"
  exit 0
fi

detect_de() {
  local d="${XDG_CURRENT_DESKTOP:-}:${DESKTOP_SESSION:-}"
  if [[ "$d" == *[Hh]yprland* ]] || pgrep -x Hyprland >/dev/null 2>&1; then echo hyprland
  elif [[ "$d" == *KDE* || "$d" == *plasma* ]] || [[ -n "${KDE_FULL_SESSION:-}" ]] \
       || pgrep -x plasmashell >/dev/null 2>&1; then echo kde
  else echo other; fi
}

# Pids whose argv is exactly `qs -c hermes-sidebar`. NOT pgrep/pkill -f: that
# matches a substring of the whole command line, so it also matches any shell
# whose own arguments mention the panel — including this script's caller.
panel_pids() {
  local proc argv
  for proc in /proc/[0-9]*/cmdline; do
    argv="$( { tr '\0' '\036' < "$proc"; } 2>/dev/null )" || continue
    [[ "$argv" == "qs"$'\036'"-c"$'\036'"hermes-sidebar"$'\036' ]] || continue
    printf '%s\n' "$(basename -- "$(dirname -- "$proc")")"
  done
}

# --- --check -----------------------------------------------------------------
# Two questions, because answering only the first is how the sibling of this
# app shipped "installed" over a machine where `qs -c <name>` found nothing:
# Quickshell resolves a config name under the SESSION's $XDG_CONFIG_HOME, so a
# panel that is complete and correct in the other root does not exist.
if [[ "$CHECK" == 1 ]]; then
  STALE=()   # things that mean the flyout does not work in this session
  NOTES=()   # true, worth saying, but not this session's problem

  WORK="$(mktemp -d "${TMPDIR:-/tmp}/hermes-flyout-check.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT

  if ! HERMES_FLYOUT_REFERENCE_BUILD=1 \
       XDG_SESSION_PATHS_HOME="$WORK" \
       XDG_SESSION_PATHS_XDG_CONFIG_HOME="$WORK/config" \
       XDG_SESSION_PATHS_XDG_DATA_HOME="$WORK/share" \
       XDG_SESSION_PATHS_SYSTEMD_USER_DIR="$WORK/units" \
       XDG_SESSION_PATHS_BIN_DIR="$WORK/bin" \
       bash "$SELF/install.sh" >"$WORK/log" 2>&1; then
    echo "could not build a reference install from $SELF:" >&2
    cat "$WORK/log" >&2
    exit 1
  fi

  compare_tree() { # compare_tree <reference root> <live root>
    local reference="$1" live="$2" file relative
    [[ -d "$reference" ]] || return 0
    while IFS= read -r -d '' file; do
      relative="${file#"$reference/"}"
      # Seeded only if absent, so presence is checked and content is not:
      # shortcuts.json is yours to edit, and flyout-dictate belongs to
      # openclaw-flyout (see the deploy step). Demanding our bytes there made
      # this check red whenever the owning repo shipped a fix, and told you to
      # run an installer that would undo it.
      case "$relative" in shortcuts.json|flyout-dictate)
        [[ -e "$live/$relative" ]] || STALE+=("$live/$relative is missing")
        continue ;;
      esac
      if [[ ! -e "$live/$relative" ]]; then
        STALE+=("$live/$relative is missing")
      elif ! cmp -s "$file" "$live/$relative"; then
        STALE+=("$live/$relative is not the version in this checkout")
      fi
    done < <(find "$reference" -type f -print0)
  }

  compare_tree "$WORK/config/quickshell/hermes-sidebar" "$QS_DIR"
  compare_tree "$WORK/share/hermes-flyout/tray"         "$TRAY_DIR"
  compare_tree "$WORK/units"                            "$UNIT_DIR"
  if [[ -d "$WORK/bin" ]]; then
    find "$WORK/bin" -type f -exec sed -i "s|$WORK/share|$XDGS_DATA_HOME|g; s|$WORK|$XDGS_HOME|g" {} +
  fi
  compare_tree "$WORK/bin" "$BIN_DIR"

  # --- the destination question ---------------------------------------------
  if [[ ! -d "$QS_DIR" ]]; then
    STALE+=("the panel is not in $QS_DIR, so \`qs -c hermes-sidebar\` cannot find it")
  elif [[ -L "$QS_DIR" ]]; then
    STALE+=("$QS_DIR is a symlink to $(readlink -f -- "$QS_DIR") — a stopgap, not an install; re-run ./install.sh")
  fi

  for orphan in "$XDGS_HOME"/.config*/quickshell/hermes-sidebar; do
    if [[ -e "$orphan" && ! -L "$orphan" && "$orphan" != "$QS_DIR" ]]; then
      STALE+=("$orphan is in a root your session does not read (it reads $XDGS_CONFIG_HOME) — re-run ./install.sh to move it")
    fi
  done

  if [[ ! -f "$UNIT_DIR/hermes-ai-bridge.service" ]]; then
    STALE+=("hermes-ai-bridge.service is not in $UNIT_DIR, where systemd --user looks")
  fi
  for orphan in "$XDGS_HOME"/.config*/systemd/user/hermes-ai-bridge.service; do
    if [[ -e "$orphan" && "$orphan" != "$UNIT_DIR/hermes-ai-bridge.service" ]]; then
      STALE+=("$orphan is a unit systemd --user does not read")
    fi
  done

  if [[ "$(detect_de)" == hyprland ]]; then
    if [[ ! -f "$HYPR_DIR/hyprland.lua" ]]; then
      STALE+=("no Hyprland Lua config in $HYPR_DIR — the panel will not start at login")
    elif ! grep -rqF "start-hermes-sidebar.sh" "$HYPR_DIR" 2>/dev/null; then
      STALE+=("nothing in $HYPR_DIR starts the panel at login")
    fi
    for other in "$XDGS_HOME"/.config*/hypr; do
      [[ -d "$other" && "$other" != "$HYPR_DIR" ]] || continue
      if grep -rqF "start-hermes-sidebar.sh" "$other" 2>/dev/null; then
        NOTES+=("$other also starts the panel, for a different session. Log into that session and re-run ./install.sh to have it there too.")
      fi
    done
  fi

  if [[ "${#STALE[@]}" -eq 0 ]]; then
    echo "The Hermes flyout matches this checkout and is where your session looks:"
    xdg_session_paths_report
    for note in "${NOTES[@]+"${NOTES[@]}"}"; do printf '\nnote: %s\n' "$note"; done
    exit 0
  fi

  echo "The Hermes flyout is NOT correctly installed for your session:" >&2
  shown=0
  for problem in "${STALE[@]}"; do
    if [[ "$shown" -ge 12 ]]; then
      printf '  - ... and %s more\n' "$(( ${#STALE[@]} - shown ))" >&2
      break
    fi
    printf '  - %s\n' "$problem" >&2
    shown=$(( shown + 1 ))
  done
  echo >&2
  xdg_session_paths_report >&2
  echo >&2
  echo "Fix it with:  ./install.sh" >&2
  exit 1
fi

# --- prerequisites (warn, don't fail) ----------------------------------------
if [[ -z "$REFERENCE" ]]; then
  command -v node     >/dev/null 2>&1 || warn "Node.js not found — needed for the bridge (install 'nodejs')."
  command -v qs       >/dev/null 2>&1 || warn "Quickshell (qs) not found — needed for the panel (install 'quickshell')."
  command -v sqlite3  >/dev/null 2>&1 || warn "sqlite3 not found — needed to read chat history (install 'sqlite')."
  command -v hermes   >/dev/null 2>&1 || warn "The 'hermes' CLI is not on PATH — the flyout needs Hermes installed to answer."
  log "Installing for your session:"
  xdg_session_paths_report
fi

# --- rescue config from a root the session does not read ---------------------
# Earlier versions wrote to a hardcoded ~/.config. Where that is not the
# session's config root, the panel was installed somewhere Quickshell never
# looks and the user's shortcuts.json went with it.
if [[ -z "$REFERENCE" && "$XDGS_HOME/.config" != "$XDGS_CONFIG_HOME" ]]; then
  xdg_session_paths_migrate "$XDGS_HOME/.config/quickshell/hermes-sidebar" "$QS_DIR" \
    "panel and shortcuts"
fi

# --- drift guard -------------------------------------------------------------
# Ported from the OpenClaw flyout, which is the same code lineage and learned
# this the expensive way: on 30 Sep 2026 an install there silently overwrote
# five weeks of live-only bridge fixes that had never been committed, and they
# were only recoverable because a hand-made backup happened to be sitting next
# to them. The bridge and shell.qml are deployed by plain overwrite and they
# are also the two files anyone debugging this edits in place.
#
# So an overwrite of a *differing* target always leaves a copy behind, and if
# the target also looks NEWER than the repo source — the signature of a local
# hand-edit the repo does not yet contain — we stop instead of writing over
# it. Reconcile into the repo first, then install. HERMES_FLYOUT_FORCE=1
# proceeds anyway (the backup is taken either way).
STAMP="$(date +%Y%m%d-%H%M%S)"
DRIFTED=()

check_drift() { # check_drift <repo source> <live target>
  local src="$1" dst="$2" bak
  [[ -e "$dst" ]] || return 0
  cmp -s "$src" "$dst" && return 0   # identical — nothing to lose
  bak="$dst.local-$STAMP"
  cp -p "$dst" "$bak"
  warn "$(basename "$dst") differs from the repo — copy saved: $bak"
  [[ "$dst" -nt "$src" ]] && DRIFTED+=("$dst")
  return 0
}

if [[ -z "$REFERENCE" ]]; then
  check_drift "$SELF/bin/hermes-ai-bridge.js" "$BIN_DIR/hermes-ai-bridge.js"
  check_drift "$SELF/quickshell/hermes-sidebar/shell.qml" "$QS_DIR/shell.qml"
  # Also guard the copy in the root the session does not read: that is where
  # the live panel has been all along, so that is where a hand-edit would be.
  if [[ "$XDGS_HOME/.config" != "$XDGS_CONFIG_HOME" ]]; then
    check_drift "$SELF/quickshell/hermes-sidebar/shell.qml" \
                "$XDGS_HOME/.config/quickshell/hermes-sidebar/shell.qml"
  fi

  if [[ ${#DRIFTED[@]} -gt 0 && -z "${HERMES_FLYOUT_FORCE:-}" ]]; then
    warn "These installed files are NEWER than this checkout and differ from it:"
    for f in "${DRIFTED[@]}"; do warn "    $f"; done
    warn "That usually means they were hand-edited after the last install, and"
    warn "those edits are not in the repo. Installing would overwrite them."
    warn "Reconcile them first (diff against the saved .local-$STAMP copy),"
    warn "then re-run. To install anyway: HERMES_FLYOUT_FORCE=1 ./install.sh"
    die "Refusing to overwrite newer local files."
  fi
fi

# --- deploy ------------------------------------------------------------------
log "Deploying bridge, panel and helper scripts"
install -Dm755 "$SELF/bin/hermes-ai-bridge.js" "$BIN_DIR/hermes-ai-bridge.js"
for f in hermes-cli-chat.sh start-hermes-sidebar.sh; do
  [[ -f "$SELF/bin/$f" ]] && install -Dm755 "$SELF/bin/$f" "$BIN_DIR/$f"
done
# flyout-dictate is one program shared with openclaw-flyout, which owns it and
# calls it by bare name from shell.qml just as we do. Both installers wrote the
# same path unconditionally, so each run clobbered the other's copy (three
# rounds of it on 3-4 Dec). Seed it only when nothing is there: a copy already
# on PATH may be newer than ours, and overwriting it is how the mic button lost
# its EasyEffects fix.
if [[ -f "$SELF/bin/flyout-dictate" && ! -e "$BIN_DIR/flyout-dictate" ]]; then
  install -Dm755 "$SELF/bin/flyout-dictate" "$BIN_DIR/flyout-dictate"
fi
mkdir -p "$QS_DIR"
cp -r "$SELF/quickshell/hermes-sidebar/." "$QS_DIR/"

# --- tray applet (optional "AI" taskbar icon that opens/closes the flyout) ----
if [[ -f "$SELF/tray/hermes-flyout-tray" ]]; then
  log "Deploying the flyout tray applet"
  mkdir -p "$TRAY_DIR"
  cp -r "$SELF/tray/." "$TRAY_DIR/"
  chmod +x "$TRAY_DIR/hermes-flyout-tray"
  install -Dm755 /dev/stdin "$BIN_DIR/start-hermes-tray.sh" <<EOF
#!/usr/bin/env bash
# Launch guard for the Hermes flyout tray. No-op if already running.
for p in /proc/[0-9]*/cmdline; do
  if tr '\0' ' ' < "\$p" 2>/dev/null | grep -q 'hermes-flyout-tray'; then exit 0; fi
done
export WAYLAND_DISPLAY="\${WAYLAND_DISPLAY:-wayland-1}"
setsid "$TRAY_DIR/hermes-flyout-tray" >/tmp/hermes-tray.log 2>&1 &
EOF
fi

# seed shortcuts.json from the example only if the user has none yet
if [[ ! -f "$QS_DIR/shortcuts.json" && -f "$QS_DIR/shortcuts.json.example" ]]; then
  cp "$QS_DIR/shortcuts.json.example" "$QS_DIR/shortcuts.json"
fi

# --- bridge service ----------------------------------------------------------
log "Installing the bridge service into $UNIT_DIR"
install -Dm644 "$SELF/systemd/hermes-ai-bridge.service" "$UNIT_DIR/hermes-ai-bridge.service"
if [[ -z "$REFERENCE" ]]; then
  # Through the session bus: a bare `systemctl --user` from a detached shell
  # fails with "failed to connect to user scope bus", which reads as "you have
  # no systemd session" and gets warned past, unit on disk and never loaded.
  xdg_session_systemctl_user daemon-reload || true
  xdg_session_systemctl_user enable --now hermes-ai-bridge.service \
    || warn "Could not enable the bridge service. Start it later with: systemctl --user enable --now hermes-ai-bridge"
fi

# --- desktop integration -----------------------------------------------------
DE="$(detect_de)"
[[ -z "$REFERENCE" ]] && log "Desktop environment: $DE"
[[ "${XDG_SESSION_TYPE:-}" == x11 ]] && warn "X11 session — the panel needs Wayland; it may not appear."

MARK_A="-- >>> hermes-flyout >>>"
MARK_B="-- <<< hermes-flyout <<<"

# Append a marked block to a Lua config file, replacing any block we wrote
# before. Idempotent, and it never touches a line the user wrote.
lua_block() { # lua_block <file> <body...>
  local file="$1"; shift
  mkdir -p "$(dirname -- "$file")"
  [[ -f "$file" ]] || : > "$file"
  if grep -qF -e "$MARK_A" "$file"; then
    sed -i '/-- >>> hermes-flyout >>>/,/-- <<< hermes-flyout <<</d' "$file"
  fi
  # Removing the old block leaves the blank line that separated it. Strip
  # trailing blank lines before re-appending, or every re-install grows the
  # file by one.
  printf '%s' "$(< "$file")" > "$file.xdgs-tmp" && mv "$file.xdgs-tmp" "$file"
  { printf '\n%s\n' "$MARK_A"; printf '%s\n' "$@"; printf '%s\n' "$MARK_B"; } >> "$file"
}

if [[ "$DE" == hyprland ]]; then
  LUA="$HYPR_DIR/hyprland.lua"
  if [[ ! -f "$LUA" ]]; then
    warn "No Hyprland Lua config at $LUA. Bind manually:"
    warn "  exec-once = qs -c hermes-sidebar"
    warn "  bind = SUPER, O, exec, qs -c hermes-sidebar ipc call sidebar toggle"
  elif grep -q 'require("custom\.execs")' "$LUA"; then
    # end-4 layout: hyprland.lua is a list of require()s and `custom/` is the
    # documented place for your own additions. Appending to hyprland.lua there
    # would be wrong twice over — a dots update overwrites it, and the block
    # would run before hyprland.lib defines `hl`.
    log "Wiring into the end-4 custom config in $HYPR_DIR/custom"
    lua_block "$HYPR_DIR/custom/execs.lua" \
      "hl.exec_cmd(\"bash $BIN_DIR/start-hermes-sidebar.sh\")" \
      "hl.exec_cmd(\"bash $BIN_DIR/start-hermes-tray.sh\")"
    lua_block "$HYPR_DIR/custom/rules.lua" \
      'hl.layer_rule({ name = "hermes-flyout-noblur", match = { namespace = "hermes-sidebar" }, blur = false })'
    # Super+O is the documented toggle, and `mod` is not defined in this
    # layout, so the key is written literally. It is also commonly taken here:
    # end-4 binds it to its own left sidebar, and the OpenClaw flyout wants it
    # too. A second bind on a taken key gives two panels on one keypress, so
    # the conflict is reported rather than created.
    if grep -rqE '"SUPER *\+ *O"' "$HYPR_DIR" --include='*.lua' 2>/dev/null; then
      warn "Super+O is already bound in your Hyprland config, so no toggle was added."
      warn "To bind one, add a free key to $HYPR_DIR/custom/keybinds.lua, e.g.:"
      warn "  hl.bind(\"SUPER + ALT + H\", hl.dsp.exec_cmd(\"qs -c hermes-sidebar ipc call sidebar toggle\"))"
      lua_block "$HYPR_DIR/custom/keybinds.lua" \
        '-- Super+O is taken by this config, so the Hermes flyout has no toggle' \
        '-- bind. Add one on a free key here; the panel is started in execs.lua.'
    else
      lua_block "$HYPR_DIR/custom/keybinds.lua" \
        'hl.bind("SUPER + O", hl.dsp.exec_cmd("qs -c hermes-sidebar ipc call sidebar toggle"), { description = "Hermes flyout" })'
    fi
    [[ -z "$REFERENCE" ]] && command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
  elif grep -q "hl\." "$LUA"; then
    # Flat layout: the user's binds live in hyprland.lua itself. A hand-wired
    # config counts as already wired — if the Lua mentions hermes-sidebar the
    # user has set this up themselves, very likely on a different key.
    if grep -q "hermes-sidebar" "$LUA" && ! grep -qF -e "$MARK_A" "$LUA"; then
      log "hyprland.lua already wires up hermes-sidebar by hand — leaving it alone"
      warn "Your own binds are kept. To take this install's defaults, remove"
      warn "your lines and re-run."
    else
      log "Adding Super+O toggle, autostart and blur rule to $LUA"
      lua_block "$LUA" \
        "hl.exec_cmd(\"bash $BIN_DIR/start-hermes-sidebar.sh\")" \
        "hl.exec_cmd(\"bash $BIN_DIR/start-hermes-tray.sh\")" \
        'hl.bind("SUPER + O", hl.dsp.exec_cmd("qs -c hermes-sidebar ipc call sidebar toggle"), { description = "Hermes flyout" })' \
        'hl.layer_rule({ name = "hermes-flyout-noblur", match = { namespace = "hermes-sidebar" }, blur = false })'
      [[ -z "$REFERENCE" ]] && command -v hyprctl >/dev/null && hyprctl reload >/dev/null 2>&1 || true
    fi
  else
    warn "$LUA does not look like a Lua config this script can extend."
    warn "Bind manually:  exec-once = qs -c hermes-sidebar"
  fi
else
  install -Dm644 /dev/stdin "$AUTOSTART_DIR/hermes-sidebar.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=Hermes flyout
Exec=qs -c hermes-sidebar
X-GNOME-Autostart-enabled=true
NoDisplay=true
EOF
  log "Added XDG autostart for the panel"
  warn "To bind Super+O: System Settings → Shortcuts → Add Command:"
  warn "  qs -c hermes-sidebar ipc call sidebar toggle"
fi

if [[ -z "$REFERENCE" ]] && command -v qs >/dev/null 2>&1; then
  mapfile -t RUNNING < <(panel_pids)
  if ! xdg_session_display_env >/dev/null; then
    # No session to launch into: an agent shell, an ssh login or a cron job.
    # Do NOT kill a panel running for the logged-in user and then fail to
    # bring it back — leave it alone and say what is needed.
    warn "No graphical session found, so the panel was not (re)started."
    warn "It will come up at next login. To start it now, from your session:"
    warn "  bash $BIN_DIR/start-hermes-sidebar.sh"
  else
    # An already-running panel still holds the shell.qml it was launched with,
    # from wherever it was launched — which, until this version, could be a
    # config root the session does not read.
    if [[ ${#RUNNING[@]} -gt 0 ]]; then
      log "Restarting the panel (pid ${RUNNING[*]}) so it loads from $QS_DIR"
      kill "${RUNNING[@]}" 2>/dev/null || true
      sleep 0.3
    else
      log "Launching the panel"
    fi
    if xdg_session_spawn qs -c hermes-sidebar; then
      sleep 1
      if [[ -z "$(panel_pids)" ]]; then
        warn "The panel was started but is not running — check it by hand:"
        warn "  qs -c hermes-sidebar"
      else
        log "Panel running: pid $(panel_pids | tr '\n' ' ')"
      fi
    else
      warn "Could not start the panel. Start it from your session with:"
      warn "  bash $BIN_DIR/start-hermes-sidebar.sh"
    fi
  fi
fi

if [[ -z "$REFERENCE" ]]; then
  cat <<DONE

Hermes flyout installed into $XDGS_CONFIG_HOME.
  • Bridge: 127.0.0.1:8788 (systemd --user service in $UNIT_DIR)
  • It answers via the Hermes agent — make sure Hermes is installed and configured.
  • Confirm it landed where your session looks:  ./install.sh --check
DONE
fi
