# Changelog

## Unreleased

- A daily quote from your own `~/.config/kelou/quotes.txt`.
- `h` opens History, showing tasks completed before today grouped by local day
  (newest day first). Pressing `Enter` reopens the selected task into Todo.
- Tasks can hold multiple notes (`n` opens the notes view; `a`/`e` open
  `$VISUAL`/`$EDITOR`/`vi`, `x` deletes with `y/n`). The latest note's first
  line shows under Current on the main screen, and the full latest note appears
  in the Waybar tooltip.
- The TUI shows a **Todo** list (oldest first) and **Done today**, with `j`/`k`
  (or arrow keys) to move, `Enter` to switch Current, `d` to mark a task done,
  and a `y/n` confirmation on `x`.
- Adding a task with `a` adds it to Todo instead of replacing the Current task
  (and makes it Current when none is set).
- Marking a task done records when it finished; notes are stored per task.
- The TUI sets its terminal window title to `Kelou` so compositors and scripts
  can find an open window.
- `kelou open` focuses an existing `Kelou` window on Hyprland, or launches the
  running `kelou` binary with `xdg-terminal-exec` or `$TERMINAL`.
- `zig build -Doptimize=safe --prefix ~/.local` (or `mise run install`) builds
  and installs `kelou` in one command.
- Non-debug `kelou` executables strip debug info by default to keep the binary
  small while retaining runtime safety checks (`-Dstrip=false` keeps debug info).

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
