#!/bin/bash
# Removes Switchboard: hooks, app, login item, VS Code / Cursor extension.
#   ./uninstall.sh          keep ~/.claude/switchboard (session state, nothing important)
#   ./uninstall.sh --purge  delete ~/.claude/switchboard as well
set -uo pipefail
cd "$(dirname "$0")"
PURGE=0; [ "${1:-}" = "--purge" ] && PURGE=1

echo "▸ Removing hooks from ~/.claude/settings.json"
python3 scripts/hooks.py uninstall

echo "▸ Stopping and removing the app"
pkill -x Switchboard 2>/dev/null || true
AGENT="$HOME/Library/LaunchAgents/com.mauricejansz.switchboard.plist"
[ -f "$AGENT" ] && rm -f "$AGENT" && echo "  login item removed"
rm -rf "$HOME/Applications/Switchboard.app"

echo "▸ Removing the companion extension"
for cli in \
  "/Applications/Visual Studio Code.app/Contents/Resources/app/bin/code" \
  "/Applications/Visual Studio Code - Insiders.app/Contents/Resources/app/bin/code-insiders" \
  "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"; do
  [ -x "$cli" ] && "$cli" --uninstall-extension mauricejansz.switchboard >/dev/null 2>&1 \
    && echo "  removed from $cli"
done

if [ "$PURGE" = 1 ]; then
  rm -rf "$HOME/.claude/switchboard" && echo "▸ Deleted ~/.claude/switchboard"
else
  rm -f "$HOME/.claude/switchboard/app.alive"
  echo "▸ Kept ~/.claude/switchboard (use --purge to delete it)"
fi
echo "✔ Switchboard removed. Backups of settings.json are in ~/.claude/settings.json.bak-switchboard-*"
