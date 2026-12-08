# Strilka

Your own mouse cursor on macOS: classic arrows in different shapes, a thicker outline, any fill color, glow, motion effects (tilt, compass, jelly, bounce, blur), trails (ghost copies, comet, ribbon, neon, dashes) and particles with lengths in seconds, minimal click effects (dot, thin ring, halo, focus, ticks, echo), a hold ring, click sounds and shake-to-find. Controlled from a menu bar item in [Hammerspoon](https://www.hammerspoon.org).

Українською: свій курсор на Mac (класичні стрілки різних форм, обводка, кольори, сліди, частинки, мінімалістичні кліки) з меню в меню-барі. Найпростіше встановлення: дай промпт з `AGENT-PROMPT.md` своєму агенту (Claude Code, Codex).

## Install

Easiest: paste [`AGENT-PROMPT.md`](AGENT-PROMPT.md) into your coding agent. It reviews the code, builds the helper on your Mac and sets everything up.

By hand (macOS 26+, Xcode Command Line Tools, Homebrew for Hammerspoon):

```sh
git clone https://github.com/maxxxximus/strilka.git ~/src/strilka
cd ~/src/strilka
./install.sh            # keeps an existing ~/.hammerspoon/cursor/skin.json
```

`install.sh` installs Hammerspoon (brew cask) if it is missing, builds the `cursor-skin` helper from `cursor-skin.m` with `clang`, copies the menu to `~/.hammerspoon/cursor-fx.lua`, adds one `require` block to `~/.hammerspoon/init.lua` and restarts Hammerspoon. Every file it replaces is backed up to `~/.hammerspoon/backups/`. No `sudo`.

## Use

- Menu bar arrow icon: shape, outline, fill, size, motion, trail, particles, clicks, presets.
- ⌃⌥⌘K own cursor on/off, ⌃⌥⌘C ring, ⌃⌥⌘F find the cursor, ⌃⌥⌘M cursor to the window center.
- Config: `~/.hammerspoon/cursor/skin.json` (the helper reloads it on `SIGHUP`).

## Remove

⌃⌥⌘K or `pkill cursor-skin` brings the system cursor back at once (also after a crash: the system unhides it with the process). To uninstall: delete `~/.hammerspoon/cursor`, `~/.hammerspoon/bin/cursor-skin`, `~/.hammerspoon/cursor-fx.lua` and the `cursor-fx` block in `~/.hammerspoon/init.lua`.

## How it works

macOS 27 ignores replacing the system cursors (`CGSRegisterCursorWithImages`), so tools like Mousecape no longer work. The helper hides the system cursor (`CGSSetConnectionProperty` "SetsCursorInBackground", a private SkyLight call), reads which cursor the app under the pointer wants (`NSCursor.currentSystemCursor`) and draws its own version in a small window at cursor level. Trails and particles go to a full-screen transparent window that exists only while something is drawn. It needs no permissions. It makes no network requests.

Preview without a mouse: `~/.hammerspoon/bin/cursor-skin --sheet out.png`, `--motion-video out.mp4`, `--click-video out.mp4` (videos need `ffmpeg` from Homebrew).

MIT license.
