#!/bin/bash
# Switchboard — one-step install.
#
#   ./setup.sh            build, install app + hooks + VS Code extension, start it
#   ./setup.sh --login    …and start Switchboard automatically at login
#   ./setup.sh --no-hooks …skip the hooks (window shows sessions, but no answering)
#
# Re-running it upgrades in place. Undo everything with ./uninstall.sh.
set -euo pipefail
cd "$(dirname "$0")"

LOGIN=0; HOOKS=1
for a in "$@"; do
  case "$a" in
    --login) LOGIN=1 ;;
    --no-hooks) HOOKS=0 ;;
    -h|--help) sed -n '2,8p' "$0"; exit 0 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done

HUD="$HOME/.claude/switchboard"
APP_DEST="$HOME/Applications/Switchboard.app"
AGENT="$HOME/Library/LaunchAgents/com.mauricejansz.switchboard.plist"
step() { printf '\n\033[1;33m▸ %s\033[0m\n' "$1"; }
die() { printf '\033[1;31m✗ %s\033[0m\n' "$1" >&2; exit 1; }

step "Checking requirements"
[ "$(uname)" = "Darwin" ] || die "Switchboard's window is macOS only."
major=$(sw_vers -productVersion | cut -d. -f1)
[ "$major" -ge 14 ] || die "macOS 14 (Sonoma) or newer is required."
command -v swiftc >/dev/null || die "swiftc not found — install the Xcode Command Line Tools: xcode-select --install"
command -v python3 >/dev/null || die "python3 not found."
command -v claude >/dev/null || echo "  note: 'claude' isn't on PATH — fine if you run it from somewhere else."
echo "  ok"

step "Building the app"
scripts/build-app.sh

step "Installing the app to ~/Applications"
pkill -x Switchboard 2>/dev/null || true
mkdir -p "$HOME/Applications"
rm -rf "$APP_DEST"
cp -R build/Switchboard.app "$APP_DEST"
echo "  $APP_DEST"

# The hook lives outside the repo, so deleting the clone doesn't break Claude.
step "Installing the hook script"
mkdir -p "$HUD/bin"
chmod 700 "$HUD"
cp hooks/switchboard-hook.py "$HUD/bin/switchboard-hook.py"
chmod 700 "$HUD/bin/switchboard-hook.py"
echo "  $HUD/bin/switchboard-hook.py"

if [ "$HOOKS" = 1 ]; then
  step "Adding hooks to ~/.claude/settings.json"
  python3 scripts/hooks.py install "$HUD/bin/switchboard-hook.py"
fi

step "Installing the VS Code / Cursor companion extension"
scripts/package-extension.sh
installed=0
for cli in \
  "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" \
  "/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/bin/code-insiders" \
  "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"; do
  if [ -x "$cli" ]; then
    "$cli" --install-extension build/switchboard-companion.vsix --force >/dev/null 2>&1 \
      && { echo "  installed in $(echo "$cli" | sed -E 's|.*/([^/]+)\.app/.*|\1|')"; installed=1; } \
      || echo "  could not install into $cli"
  fi
done
[ "$installed" = 1 ] || echo "  no VS Code / Cursor found — skipped (only needed to answer, reply and jump to a session from the window)"

if [ "$LOGIN" = 1 ]; then
  step "Starting Switchboard at login"
  mkdir -p "$(dirname "$AGENT")"
  cat > "$AGENT" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.mauricejansz.switchboard</string>
  <key>ProgramArguments</key><array><string>/usr/bin/open</string><string>-a</string><string>$APP_DEST</string></array>
  <key>RunAtLoad</key><true/>
</dict></plist>
PLIST
  echo "  $AGENT"
fi

step "Starting Switchboard"
open "$APP_DEST"

cat <<'EOF'

✔ Done. The window sits top-right — drag it by its header.

  • Already-running Claude sessions pick up the hooks automatically.
  • VS Code / Cursor windows that were already open: run
    "Developer: Restart Extension Host" once. If answering from the window
    still doesn't work, use "Extensions: Install from VSIX…" and pick
    build/switchboard-companion.vsix in this folder.
  • Check it: cat ~/.claude/switchboard/extensions/*.json shows the version
    each editor window has loaded.
  • Settings, Show / Hide and Quit are in the ✳︎ menu-bar icon.
  • Remove everything again with ./uninstall.sh
EOF
