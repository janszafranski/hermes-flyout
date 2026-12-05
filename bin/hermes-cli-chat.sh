#!/usr/bin/env bash
# hermes-cli-chat.sh — flyout ❯ hand-off.
#
# Launched by the Hermes sidebar's ❯ button. Runs the CLI chat on the same
# session as the flyout, and — however the chat exits (type /exit, Ctrl+D, or
# Ctrl+C) — brings the flyout back, shown + pinned ("locked"), with the same
# conversation.
set -u
: "${WAYLAND_DISPLAY:=wayland-1}"
export WAYLAND_DISPLAY
reopen() { qs -c hermes-sidebar ipc call sidebar lock >/dev/null 2>&1; }
on_sig() { local s="$1"; reopen; trap - EXIT HUP INT TERM; kill -s "$s" $$; }
trap reopen EXIT
trap 'on_sig HUP' HUP
trap 'on_sig INT' INT
trap 'on_sig TERM' TERM
hermes chat --continue hermes-flyout --create-if-missing --tui "$@"
