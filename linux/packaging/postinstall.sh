#!/bin/sh
# The service starts with every user's session. It listens for that user's own devices only.
if command -v systemctl >/dev/null 2>&1; then
  systemctl --global enable syncliko.service >/dev/null 2>&1 || true
  # After an update: whoever has it running gets the new one now. The agent of the desktop follows by itself.
  for u in $(loginctl list-users --no-legend 2>/dev/null | awk '{print $1}'); do
    systemctl --user --machine="$u@.host" daemon-reload >/dev/null 2>&1 || true
    systemctl --user --machine="$u@.host" try-restart syncliko.service >/dev/null 2>&1 || true
  done
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then gtk-update-icon-cache -q /usr/share/icons/hicolor || true; fi
exit 0
