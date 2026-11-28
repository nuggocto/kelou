# 0003: Poll every 250 ms instead of using inotify

Accepted, 2026-11-28.

## Context

Both the Waybar watcher (`kelou status --waybar --watch`) and the open TUI need
to notice external database changes (such as right-clicking Waybar to run
`kelou toggle`), handle database deletion or atomic replacement, and keep the
countdown up to date.

The original implementation watched `$XDG_DATA_HOME/kelou` with Linux
`inotify`, classified `kelou.db` vs `kelou.db-journal` events, aligned timer
ticks to wall-clock second boundaries, tracked `last_rendered_state` to avoid
missed expiries, and maintained a separate polling fallback when `inotify` was
unavailable. That required `src/inotify.zig` plus event-driven state across
`src/watch.zig`, `src/watch_linux.zig`, and `src/tui.zig`.

## Decision

Remove `inotify` and poll every 250 ms in both the watcher and the TUI helper
thread.

- The watcher runs one loop: `statx` the database path (reopening on device or
  inode change, emitting idle when missing), check `PRAGMA data_version`,
  reload when changed (`Store.load` also rechecks `PRAGMA user_version`), render
  and emit only when the JSON line changes, then sleep up to 250 ms by polling
  stdout (`fd 1`, `events = 0`) so a closed Waybar pipe wakes it immediately
  with `POLLERR`/`POLLHUP`.
- The TUI helper thread polls only its `eventfd` (for `SIGHUP`/`SIGTERM` and
  shutdown) with a 250 ms timeout and posts `.tick`. The main loop checks
  `PRAGMA data_version` on each tick and redraws.

## Consequences

- External changes (`kelou toggle`, deletes, replacements) appear within at
  most 250 ms instead of ~25 ms, which is still immediate to the eye.
- Each process wakes about four times per second to run one `stat` and one
  `PRAGMA data_version` read (a single page-header check in SQLite), which is
  negligible on a desktop.
- Removes `src/inotify.zig`, event classification, tick alignment, and the
  separate fallback path, cutting watcher and TUI complexity substantially.
