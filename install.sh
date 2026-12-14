#!/bin/sh
# Installs or updates ghr on your computer: generates the Caddyfile from your project list,
# copies it and run.sh to ~/.local/share/ghr, and (re)starts a launchd agent that keeps the
# gateway running. Run it from your clone of this repo, outside any dev box's mounted checkout, and
# again after every change to the project list or to this repo.
set -eu

src=$(cd "$(dirname "$0")" && pwd)
conf=${GHR_PROJECTS:-$HOME/.config/ghr/projects}
dest="$HOME/.local/share/ghr"
label=local.ghr
plist="$HOME/Library/LaunchAgents/$label.plist"

if [ ! -f "$conf" ]; then
	echo "ghr: no project list at $conf. Start from the example:" >&2
	echo "  mkdir -p \"$(dirname "$conf")\" && cp \"$src/projects.example\" \"$conf\"" >&2
	exit 1
fi
command -v caddy >/dev/null || { echo "ghr: caddy not found: brew install caddy" >&2; exit 1; }

mkdir -p "$dest" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT
sh "$src/gen-caddyfile.sh" "$conf" >"$tmp"
caddy validate --config "$tmp" --adapter caddyfile >/dev/null
install -m 0644 "$tmp" "$dest/Caddyfile"
install -m 0755 "$src/run.sh" "$dest/run.sh"

cat >"$plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>$dest/run.sh</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>StandardOutPath</key><string>$HOME/Library/Logs/ghr.log</string>
	<key>StandardErrorPath</key><string>$HOME/Library/Logs/ghr.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$plist"

echo "ghr running (log: ~/Library/Logs/ghr.log). Projects:"
sed 's/#.*//' "$conf" | awk 'NF == 3 { printf "  %-16s 127.0.0.1:%s  %s\n", $1, $2, $3 }'
echo "Grant each project's box its own port, from that project's checkout: fy allow add 127.0.0.1:<port>"
