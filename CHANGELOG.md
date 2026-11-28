# Changelog

## 0.0.1 - 2026-11-28

First working build: start a timer in the terminal, close it, and keep the
countdown visible in Waybar across workspaces.

- **TUI (`kelou`):** add (`a`), rename (`e`), or delete (`x`) a Current task;
  start, pause, resume, or stop focus and break intervals (`Space`, `p`, `b`,
  `s`); edit focus and break durations from 1 to 180 minutes (`t`, defaults 25
  and 5); quit with `q` or `Ctrl-C`. Letter shortcuts work in either case, and
  external pause/resume changes appear live in the open TUI.
- **Waybar watcher (`kelou status --waybar --watch`):** streams single-line
  Waybar JSON (`text`, `tooltip`, `class`) as the timer ticks or changes state.
  Stays idle before first launch and picks up new sessions without restarting
  Waybar.
- **One-shot commands:** `kelou status` prints the current timer and task (or
  nothing when idle) for shells and other bars; `kelou toggle` pauses or
  resumes an active interval.
- **Survives closing and sleep:** timers track their target deadline rather
  than relying on a background daemon, so running intervals keep counting after
  closing the TUI, suspending, or rebooting, and paused intervals keep their
  remaining time.
- **Local storage:** saved in `$XDG_DATA_HOME/kelou/kelou.db` (default
  `~/.local/share/kelou/kelou.db`), created on first TUI launch.
