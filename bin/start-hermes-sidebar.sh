#!/usr/bin/env bash
# Launch guard for the Hermes flyout: start it only if not already running.
# hyprland.start can fire more than once on boot; this makes repeats a no-op.
pgrep -f 'qs -c hermes-sidebar' >/dev/null && exit 0
exec qs -c hermes-sidebar
