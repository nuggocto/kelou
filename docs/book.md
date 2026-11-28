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

`mise run build` writes the binary to `zig-out/bin/kelou`. `mise run test` runs
the test suite in both `debug` and `safe` optimize modes. Use `mise run release`
to build an optimized `safe` binary, and `mise run fmt` to check formatting.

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
without invoking `busy_timeout`.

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
- Unrecognized commands or invalid flags print usage to stderr and exit `2`.
