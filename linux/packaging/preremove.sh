#!/bin/sh
# Not before an update: dpkg says "upgrade", rpm 1. Arch runs this only for a removal.
case "${1:-}" in upgrade|1) exit 0 ;; esac
if command -v systemctl >/dev/null 2>&1; then
  systemctl --global disable syncliko.service >/dev/null 2>&1 || true
  # Or it would go on sharing the clipboard until the next login. The agent of the desktop ends when its service and its program are gone.
  for u in $(loginctl list-users --no-legend 2>/dev/null | awk '{print $1}'); do
    systemctl --user --machine="$u@.host" stop syncliko.service >/dev/null 2>&1 || true
  done
fi
exit 0
