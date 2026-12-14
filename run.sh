#!/bin/sh
# Starts the ghr gateway with the token from the macOS Keychain. Run by launchd from the
# installed copy in ~/.local/share/ghr/ (see install.sh).
set -eu
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin

if ! GHR_TOKEN=$(security find-generic-password -s ghr -a "$USER" -w 2>/dev/null) || [ -z "$GHR_TOKEN" ]; then
	echo "ghr: no token in the Keychain. Add it with:" >&2
	echo "  security add-generic-password -s ghr -a \"\$USER\" -w" >&2
	exit 1
fi
export GHR_TOKEN

exec caddy run --config "$(dirname "$0")/Caddyfile" --adapter caddyfile
