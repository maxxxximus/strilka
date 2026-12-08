#!/bin/bash
# Installs the own-cursor feature (cursor-skin helper + cursor-fx Hammerspoon menu)
# for the current user from the folder this script lives in.
#
#   ./install.sh            keep an existing ~/.hammerspoon/cursor/skin.json
#   ./install.sh --config   replace skin.json with the one from this folder
#
# Safe to re-run. Every file it replaces is copied to ~/.hammerspoon/backups/cursor-<time>/.
# CURSOR_NO_START=1 skips the restart (for tests).
# Rollback: ⌃⌥⌘K in the menu, or `pkill cursor-skin` (the system cursor comes back at once).
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
HS="$HOME/.hammerspoon"
BK="$HS/backups/cursor-$(date +%Y%m%d-%H%M%S)"
FORCE_CONF=0
[[ "${1:-}" == "--config" ]] && FORCE_CONF=1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"

say() { printf '%s\n' "$*"; }
die() { printf 'install: %s\n' "$*" >&2; exit 1; }

for f in cursor-skin.m cursor-fx.lua; do
  [[ -f "$SRC/$f" ]] || die "missing $f in $SRC"
done

backup() {
  [[ -e "$1" ]] || return 0
  mkdir -p "$BK"
  cp -p "$1" "$BK/"
}

put() { # put <src> <dst>: copy unless it is the same file
  [[ "$1" -ef "$2" ]] && return 0
  cmp -s "$1" "$2" && return 0
  backup "$2"
  cp "$1" "$2"
}

# 1. Hammerspoon
APP=""
for a in /Applications/Hammerspoon.app "$HOME/Applications/Hammerspoon.app"; do
  [[ -d "$a" ]] && APP="$a"
done
if [[ -z "$APP" ]]; then
  command -v brew >/dev/null || die "no Hammerspoon and no Homebrew: install Hammerspoon from https://www.hammerspoon.org and re-run"
  say "Installing Hammerspoon (brew cask)..."
  brew install --cask hammerspoon
  APP=/Applications/Hammerspoon.app
  [[ -d "$APP" ]] || die "Hammerspoon.app not found after brew install"
  xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true
  defaults read org.hammerspoon.Hammerspoon SUEnableAutomaticChecks >/dev/null 2>&1 \
    || defaults write org.hammerspoon.Hammerspoon SUEnableAutomaticChecks -bool true
fi
say "Hammerspoon: $APP"

# 2. Build the helper from source (native arch, no quarantine on a local build)
xcrun --find clang >/dev/null 2>&1 || die "no clang: run xcode-select --install and re-run"
mkdir -p "$HS/cursor" "$HS/bin"
TMPBIN="$(mktemp "$HS/bin/.cursor-skin.XXXXXX")"
trap 'rm -f "$TMPBIN"' EXIT
xcrun clang -fobjc-arc -O2 -Wall -framework AppKit -framework QuartzCore \
  -o "$TMPBIN" "$SRC/cursor-skin.m"
chmod 755 "$TMPBIN"
backup "$HS/bin/cursor-skin"
mv -f "$TMPBIN" "$HS/bin/cursor-skin"
say "Helper built: $HS/bin/cursor-skin"

# 3. Sources, menu, config
put "$SRC/cursor-skin.m" "$HS/cursor/cursor-skin.m"
put "$SRC/cursor-fx.lua" "$HS/cursor-fx.lua"
[[ -f "$SRC/install.sh" ]] && put "$SRC/install.sh" "$HS/cursor/install.sh"
if [[ -f "$SRC/skin.json" ]] && { [[ $FORCE_CONF == 1 ]] || [[ ! -f "$HS/cursor/skin.json" ]]; }; then
  put "$SRC/skin.json" "$HS/cursor/skin.json"
  say "Config: $HS/cursor/skin.json (from pack)"
else
  say "Config: kept existing $HS/cursor/skin.json"
fi

# 4. init.lua
INIT="$HS/init.lua"
NEW_INIT=0
if [[ ! -f "$INIT" ]]; then
  NEW_INIT=1
  cat > "$INIT" <<'EOF'
-- Hammerspoon config
require("hs.ipc")
pcall(function()
  local prefix = hs.fs.attributes("/opt/homebrew/bin") and "/opt/homebrew" or "/usr/local"
  hs.ipc.cliInstall(prefix, true)
end)
hs.autoLaunch(true)
EOF
  say "Created $INIT"
fi
if ! grep -q 'cursor-fx' "$INIT"; then
  [[ $NEW_INIT == 1 ]] || backup "$INIT"
  cat >> "$INIT" <<'EOF'

-- Own cursor (outline, colors, arrow shapes, trails, particles): menu bar + ⌃⌥⌘K/C/F/M
do
  local ok, err = pcall(require, "cursor-fx")
  if not ok then hs.printf("cursor-fx load error: %s", tostring(err)) end
end
EOF
  say "Added cursor-fx to $INIT"
fi

# 5. (Re)start: the menu module starts the helper when Hammerspoon loads it
if [[ "${CURSOR_NO_START:-0}" == 1 ]]; then say "CURSOR_NO_START=1: not starting"; exit 0; fi
pkill -TERM -x cursor-skin 2>/dev/null || true
if pgrep -x Hammerspoon >/dev/null; then
  HSCLI="$(command -v hs || true)"
  if [[ -n "$HSCLI" ]] && "$HSCLI" -t 5 -c 'hs.timer.doAfter(0.3, hs.reload); return "ok"' >/dev/null 2>&1; then
    say "Hammerspoon config reloaded"
  else
    killall Hammerspoon 2>/dev/null || true
    sleep 1
    open -g -a "$APP"
    say "Hammerspoon restarted"
  fi
else
  open -g -a "$APP"
  say "Hammerspoon started"
fi

for _ in 1 2 3 4 5 6 7 8 9 10; do
  pgrep -x cursor-skin >/dev/null && break
  sleep 0.5
done
if pgrep -x cursor-skin >/dev/null; then
  say "OK: cursor-skin running (pid $(pgrep -x cursor-skin))"
else
  say "Helper is not running yet: open the cursor menu in the menu bar and turn on «Свій курсор» (⌃⌥⌘K)"
fi
[[ -d "$BK" ]] && say "Backups: $BK"
exit 0
