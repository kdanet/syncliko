#!/bin/sh
# The service starts with every user's session. It listens for that user's own devices only.
if command -v systemctl >/dev/null 2>&1; then systemctl --global enable syncliko.service >/dev/null 2>&1 || true; fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then gtk-update-icon-cache -q /usr/share/icons/hicolor || true; fi
exit 0
