# Kelou

## Building

Kelou needs [mise](https://mise.jdx.dev/) (which installs the pinned Zig 0.17.1
toolchain) and the system SQLite library (`pacman -S sqlite` on Arch Linux).

```sh
mise install
mise run fetch
mise run build
mise run test
```

`mise run build` writes `kelou` to `zig-out/bin/kelou`. `mise run test` runs
the test suite in both `debug` and `safe` optimize modes. Use
`mise run release` to build a stripped `safe` binary (`-Dstrip=false` keeps
debug info), `mise run install` to install `kelou` into `~/.local/bin`, and
`mise run fmt` to check formatting. GitHub Actions uses `mlugg/setup-zig`
(reading the Zig version from `build.zig.zon`) to run formatting, debug and
safe tests, and the release build on every pull request and push to `shrek`;
`mise` is for local work only, and `mise.toml` and `build.zig.zon` must name
the same Zig version.

## Timer core

`src/timer.zig`, `src/transition.zig`, and `src/bar.zig` hold the timer state
machine, countdown arithmetic, and bar text formatting as pure code. None of
them touch files, SQLite, the terminal, or the system clock. Every function
that needs the current time takes `now_ms` (UTC Unix epoch milliseconds) as an
argument, so tests can drive the real code with an injected clock and replay
any seeded run.

A running interval stores its UTC target deadline and its own duration rather
than decrementing a counter on disk every second. Pausing replaces the
deadline with the remaining milliseconds; resuming sets a new deadline from
that saved value. Because the deadline is a wall-clock timestamp, time spent
suspended or powered off still counts, no background daemon is needed, and the
TUI and Waybar watcher agree on the remaining time by reading the same record
and running the same formatting function.

## Storage

`src/sqlite.zig` holds hand-written `extern "c"` declarations for the 17
SQLite functions Kelou calls, linked against the system `libsqlite3`. Keeping
the declarations in one file avoids fetching `translate-c` for offline Arch and
Nix builds, and the adapter tests call every declared function to catch ABI
mismatches.

`src/store.zig` manages schema version 1 in two tables: `tasks` (id and byte-
bounded UTF-8 title) and a single-row `state` table (`CHECK (id = 1)`) storing
`current_task_id`, the timer columns, and focus/rest minute preferences. Table
`CHECK` constraints enforce valid timer shapes directly in SQLite (idle clears
all timer fields; running needs phase, deadline, and interval; paused needs
`remaining_ms` between `1` and `interval_ms`; a focus timer requires a Current
task). On read, `Store.load` still validates every column and returns
`error.CorruptState` instead of asserting on disk data.

Kelou uses rollback-journal mode (`PRAGMA journal_mode = DELETE`) instead of
WAL so `kelou status` can open the database strictly `SQLITE_OPEN_READONLY`
without failing when no WAL `-shm` file exists. Every write runs inside
`BEGIN IMMEDIATE` and decides transitions from state read inside that
transaction; in rollback mode, two deferred transactions that read and then
upgrade to a write would collide with an immediate `SQLITE_BUSY` deadlock
without invoking `busy_timeout`. Write paths take an injected `clock.Clock` and
read the wall clock only after `BEGIN IMMEDIATE` acquires the write lock, so a
busy wait cannot decide a transition from a stale timestamp. Adding and
selecting a new Current task runs in one atomic `createCurrentTask` transaction
that rolls back if focus is active, and `renameTask` uses `RETURNING id`
to report `error.TaskNotFound` if the target row was deleted.

`Store.load` writes the Current task title into the caller's buffer and returns
a value-safe `Loaded` struct holding only `title_len`, avoiding dangling slices
if `Loaded` is copied.

Only `OpenMode.create` (the TUI on startup) creates the file and runs
`PRAGMA user_version` migrations. `read_only` and `read_write` commands never
create or migrate the database, returning `error.SchemaTooOld` or
`error.SchemaTooNew` when `user_version` does not match the binary.

## Commands

All commands read and write `$XDG_DATA_HOME/kelou/kelou.db`, falling back to
`$HOME/.local/share/kelou/kelou.db` when `XDG_DATA_HOME` is unset, empty, or
relative. Only the TUI (`kelou`) creates the directory and database file.

- `kelou --version`: prints `kelou <version> (SQLite <version>)` and exits `0`.
- `kelou status`: opens the database read-only and prints the bar text followed
  by a newline. Prints nothing and exits `0` when idle or before the database
  exists. Exits `1` with one error line on stderr if the database cannot be
  read, is damaged, or has an unsupported schema version.
- `kelou toggle`: pauses a running interval or resumes a paused one inside
  `BEGIN IMMEDIATE`. Does nothing and exits `0` when idle, expired, or before
  the database exists. Exits `1` with one error line on stderr on busy timeout,
  schema mismatch, or database errors.
- `kelou open`: focuses an existing `Kelou` window on Hyprland (parsing
  `hyprctl clients -j` with `std.json`), or replaces the process with
  `xdg-terminal-exec <kelou>` or `$TERMINAL -e <kelou>` using the running
  binary's own path. Exits `1` with an error if neither launcher is available.
- Unrecognized commands or invalid flags print usage to stderr and exit `2`.

## Waybar watcher

`kelou status --waybar --watch` (`src/watch.zig`, `src/watch_linux.zig`, and
`src/waybar.zig`) streams one line of Waybar JSON whenever the displayed state
changes. It uses fixed buffers, allocates nothing per tick, and keeps one
`SQLITE_OPEN_READONLY` connection without holding a read transaction between
wake-ups.

The watcher moves between three states:

- **No file yet:** emits `{"text":"","tooltip":"","class":["idle"]}` once and
  polls for the database path every second until the TUI creates it.
- **Open:** keeps one read-only SQLite connection open and watches the database
  directory with `inotify`. Each wake compares `PRAGMA data_version` against
  the last seen value and reloads only when another connection wrote. `Store.load`
  rechecks `PRAGMA user_version` on every reload, so an in-place schema upgrade
  from a newer binary immediately surfaces the out-of-date error. If `inotify`
  cannot watch the directory, the fallback 1-second poll closes and reopens the
  database by path so replaced files are picked up.
- **Error:** transient `Busy` and `ReadOnlyRollback` errors keep the last line
  and retry after a second. Persistent errors (unsupported `user_version`,
  corrupt database, or permission failure) emit `class: ["error"]`, close the
  handle, and retry every second so the bar recovers once the problem clears.

Only `deleted`, `moved_from`, and `moved_to` events named `kelou.db` close the
handle (preventing the watcher from staying pinned to an unlinked inode), then
immediately reopen a replacement file or drop back to idle polling. Events
named `kelou.db-journal` only trigger a `data_version` check, because rollback
mode creates and deletes the journal on every write.

While a timer is running and not expired, the watcher wakes at the next
wall-clock second (`1000 - now_ms % 1000`). Paused, expired, and idle timers
set no tick and block on `inotify` only once the emitted line matches the
current state; if a deadline passes after render or during an ignored event,
the next wait uses timeout `0` so `Time's up` or `Break over` is never skipped.
The watcher ignores `SIGPIPE`, includes stdout in its `poll` set with
`events = 0` so a closed Waybar pipe wakes `wait` with `POLLERR`/`POLLHUP` even
while idle or paused, and exits cleanly with status `0` on `error.BrokenPipe`.

Waybar module example:

```jsonc
"custom/kelou": {
  "exec": "kelou status --waybar --watch",
  "return-type": "json",
  "escape": true,
  "max-length": 48,
  "restart-interval": 5,
  "on-click": "kelou open",
  "on-click-right": "kelou toggle"
}
```

On Omarchy, `"on-click"` can use `"omarchy-launch-or-focus-tui kelou"` instead.

## TUI

Running `kelou` opens the terminal interface built on `libvaxis` (`src/tui.zig`,
`src/keymap.zig`, and `src/view.zig`). The TUI is the only command that creates
the data directory (`$XDG_DATA_HOME/kelou` or `~/.local/share/kelou`) and the
SQLite database. After entering the alternate screen, it sets the terminal
window title to `Kelou` via `setTitle` so compositor rules and `kelou open`
can find and focus an open window.

Keys in the current build (letter shortcuts are case-insensitive; typing into
an input keeps the case you type):

- `a`: create a new task and make it Current (refused while focus is active)
- `e`: rename the Current task in place
- `x`: delete the Current task
- `Space`: start focus when idle, expired, or on a break; pause or resume focus
- `p`: pause or resume the active interval (focus or break)
- `b`: start a break
- `s`: stop the active timer
- `t`: edit focus and break durations in minutes (`Tab` switches fields)
- `q` or `Ctrl-C`: quit

Because `libvaxis`'s event loop owns terminal reads, the TUI spawns one helper
thread that polls a shared `inotify` watch on the data directory alongside an
`eventfd` and a wall-clock-aligned 1-second timeout. The helper thread posts
`.tick`, `.db_changed`, and `.quit` events into the `libvaxis` loop and is
woken and joined before exit. Reloading reads `PRAGMA data_version` before
calling `Store.load` and publishes both together, so a commit between the two
calls triggers another reload on the next check. `drawAndRender` calls
`vx.render` before returning because `libvaxis` cells borrow the slices printed
by `win.print` until render flushes them. `Space` is sent as a `.space` action
and resolved inside `transition.decide` under the write lock, and renaming
captures the target task id when the editor opens so an external task change
cannot overwrite a different row.

`SIGHUP` and `SIGTERM` (sent when a compositor closes the terminal window) run
an async-signal-safe handler that writes to the helper thread's `eventfd`. The
helper thread sets an atomic `quit_requested` flag before posting `.quit`, and
the main loop checks that flag after every event so a full event queue cannot
drop shutdown. Normal `defer`s leave the alternate screen and restore terminal
mode; `vaxis.Panic` handles terminal recovery on panics.
