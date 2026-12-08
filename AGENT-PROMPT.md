# Prompt: install Strilka with your AI agent

Paste everything below the line into Claude Code, Codex or another coding agent that can run commands on your Mac.

---

You are helping me install **Strilka**, an open-source custom mouse cursor for macOS: classic arrow shapes, outline, colors, motion trails, particles and minimal click effects, controlled from a Hammerspoon menu bar item. Build it from source on my Mac and check the code before you run anything.

Source: https://github.com/maxxxximus/strilka (MIT).

Rules: tell me what you do before each step. No `sudo`, do not disable SIP or Gatekeeper, do not touch system files. Everything goes to my home folder. If a step fails, show me the exact command and output instead of guessing.

1. **Check the Mac.** Run `sw_vers` and `uname -m` (needs macOS 26 or newer). Check the Xcode Command Line Tools with `xcode-select -p`; if missing, ask me to run `xcode-select --install` and wait. Check Homebrew with `command -v brew`; if missing and Hammerspoon is not installed in `/Applications`, ask me to install Homebrew (https://brew.sh) or Hammerspoon (https://www.hammerspoon.org) and wait.

2. **Get the code.** Clone the repository into `~/src/strilka`, or `git pull` if it is already there. Tell me the latest commit.

3. **Review before running.** Read `cursor-skin.m`, `cursor-fx.lua` and `install.sh` and tell me in a few sentences:
   - what the helper does and which private macOS functions it uses (expected: SkyLight functions to hide the system cursor and draw its own, `CGSSetConnectionProperty`, `CGSCopyRegisteredCursorImages`);
   - whether it makes any network requests (expected: none);
   - what `install.sh` changes (expected: installs Hammerspoon with brew if missing, writes only under `~/.hammerspoon/`, backs up what it replaces).
   If you find anything else (network calls, reading my files, logging keystrokes), stop and show me the code.

4. **Check for an existing Hammerspoon setup.** If `~/.hammerspoon/init.lua` exists, show me its first lines and tell me that the installer will only append one `require("cursor-fx")` block to it and back the file up first.

5. **Install.** From `~/src/strilka` run `./install.sh`. It prints each step and ends with `OK: cursor-skin running`. If it only says the helper is not running yet, open the arrow icon in the menu bar and turn on «Свій курсор» (⌃⌥⌘K).

6. **First launch of Hammerspoon.** If Hammerspoon opened its Preferences window, tell me I can close it. Strilka does not need the Accessibility permission; hotkeys and the menu work without it. Suggest turning on "Launch Hammerspoon at login" there if it is not on (the installer also sets it).

7. **Verify.** Run `pgrep -x cursor-skin` and `ps -o rss= -p $(pgrep -x cursor-skin)` (memory should be around 10-20 MB). Run `pkill -USR2 -x cursor-skin; sleep 0.5; cat ~/.hammerspoon/cursor/state.txt` and check `skin=1`. Ask me to move the mouse and confirm I see the new cursor and the arrow icon in the menu bar.

8. **Explain to me:**
   - the menu bar arrow icon holds everything: arrow shape, outline, fill, size, motion, trail (length in seconds), particles, clicks, presets;
   - ⌃⌥⌘K turns my cursor on and off, ⌃⌥⌘F finds the cursor;
   - rollback: ⌃⌥⌘K or `pkill cursor-skin`, the system cursor comes back at once;
   - update later: `cd ~/src/strilka && git pull && ./install.sh` (my settings stay);
   - full removal: the steps in the README "Remove" section.
