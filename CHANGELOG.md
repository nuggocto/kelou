# Changelog

## Unreleased

- Create Kelou's data directory with mode `0700` and tighten existing group or
  other permissions on TUI start.
- Show the latest 100 notes (oldest first) in the notes view, with a notice
  when older notes exist.
- Reopen and reload automatically in the TUI if `kelou.db` is replaced or
  removed on disk (and keep edited note text in its temp file if replaced while
  the editor is open).
- Keep terminal resize working after returning from the external note editor on
  terminals with in-band resize (such as Ghostty).
- Guard task renames/deletes and note edits/deletes against reused IDs and
  concurrent changes from another window (keeping edited note text in its temp
  file on conflict).
- Make adding a task (`a`) atomic so two open windows cannot race on whether a
  new task becomes Current or goes to Todo.
- Recheck the database schema version after acquiring the write lock so an older
  binary cannot write to an upgraded database.

## 0.0.2 - 2026-11-28

Daily workflow: a Todo list, notes, History, and a daily quote, plus native
Arch support.

- **Todo** (oldest first) and **Done today** lists on the main screen: `a` adds
  to Todo instead of replacing Current (becoming Current when none is set),
  `j`/`k` (or arrows) move, `Enter` switches Current, `d` marks a task done,
  and `x` asks `y/n` before deleting.
- Task notes (`n` opens the notes view; `a`/`e` open `$VISUAL`/`$EDITOR`/`vi`,
  `x` deletes with `y/n`). The latest note's first line shows under Current,
  and the full latest note appears in the Waybar tooltip.
- History (`h`) shows tasks completed before today grouped by local day (newest
  day first); `Enter` reopens a task into Todo.
- Daily quote read from your own `~/.config/kelou/quotes.txt` (or
  `$XDG_CONFIG_HOME/kelou/quotes.txt`), rotating at local midnight.
- `kelou open` focuses an existing `Kelou` window on Hyprland (the TUI sets its
  window title to `Kelou`), or launches `kelou` with `xdg-terminal-exec` or
  `$TERMINAL`.
- `zig build -Doptimize=safe --prefix ~/.local` (or `mise run install`) builds
  and installs a stripped safe binary in one command (`-Dstrip=false` keeps
  debug info).
- Opening `kelou` upgrades a `0.0.1` database automatically in one transaction.

## 0.0.1 - 2026-11-28

First working build: start a timer in the terminal, close it, and keep the
countdown visible in Waybar across workspaces.

- The TUI (`kelou`) adds (`a`), renames (`e`), or deletes (`x`) a Current task,
  starts, pauses, resumes, or stops focus and break intervals (`Space`, `p`,
  `b`, `s`), edits focus and break durations from 1 to 180 minutes (`t`,
  defaults 25 and 5), and quits with `q` or `Ctrl-C`. Letter shortcuts work in
  either case, and external pause/resume changes appear live in the open TUI.
- `kelou status --waybar --watch` streams single-line Waybar JSON (`text`,
  `tooltip`, `class`) as the timer ticks or changes state, staying idle before
  first launch and picking up new sessions without restarting Waybar.
- `kelou status` prints the current timer and task once (or nothing when idle)
  for shells and other bars, and `kelou toggle` pauses or resumes an active
  interval.
- Running intervals store their target deadline instead of relying on a
  background daemon, so they keep counting after closing the TUI, suspending,
  or rebooting, and paused intervals keep their remaining time.
- Kelou stores its database at `$XDG_DATA_HOME/kelou/kelou.db` (default
  `~/.local/share/kelou/kelou.db`), created on first TUI launch.
