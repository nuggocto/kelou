# Kelou

## Rules the implementation must preserve

- Only the user finishes a task or starts the next interval. Reaching the
  deadline changes what the views display; it does not finish the task or start
  a break.
- Every form of `kelou status` is read-only and never creates the database, and
  neither does `kelou toggle`. Before the first TUI launch, status commands
  report idle so the watcher picks up the first session without a Waybar
  restart.
- Both views calculate time remaining from the same saved deadline and format it
  with the same function (`timer.formatRemaining`). Running intervals count time
  spent asleep; paused intervals keep their saved time even if every Kelou
  process exits.
- A focus interval always has a Current task, and that task stays Current until
  the interval stops.
- Every state change is decided inside one `BEGIN IMMEDIATE` transaction, from
  state read in that transaction.

## Building

Kelou needs [mise](https://mise.jdx.dev/) (which installs the pinned Zig 0.17.1
toolchain) and the system SQLite library (`pacman -S sqlite` on Arch Linux).

```sh
mise install
mise run fetch
mise run build
mise run test
```

`mise run build` writes `kelou` to `zig-out/bin/kelou`. `mise run test` runs the
unit and CLI test suites in both `debug` and `safe` optimize modes, including
`src/tui.zig` (`AppState` driven against a temporary directory and SQLite
database without a terminal, registered in `src/main.zig`). Use
`mise run release` to build a stripped `safe` binary (`-Dstrip=false` keeps
debug info), `mise run install` to install `kelou` into `~/.local/bin`, and
`mise run fmt` to check formatting. GitHub Actions uses `mlugg/setup-zig`
(reading the Zig version from `build.zig.zon`) to run formatting, safe tests,
and the release build on every pull request and push to `shrek`; `mise` is for
local work only, and `mise.toml` and `build.zig.zon` must name the same Zig
version.

For reproducible source builds, `flake.nix` pins `pkgs.zig_0_17` and builds
offline from `nix/deps.nix` (generated with `zon2nix`); the build dereferences
the `linkFarm` directory with `cp -rL` into `$TMPDIR` so Zig's relative paths
from `--system` stay valid when running `uucode_generate`. See
`docs/decisions/0004-release-binary-and-aur-bin.md` for the tradeoffs behind
shipping a prebuilt binary and `kelou-bin`.

## Timer core

`src/timer.zig`, `src/transition.zig`, and `src/bar.zig` hold the timer state
machine, countdown arithmetic, and bar text formatting as pure code. None of
them touch files, SQLite, the terminal, or the system clock. Every function
that needs the current time takes `now_ms` (UTC Unix epoch milliseconds) as an
argument, so tests can drive the real code with an injected clock and replay
any seeded run.

A running interval stores its UTC target deadline and its own duration rather
than decrementing a counter on disk every second. Pausing replaces the deadline
with the remaining milliseconds; resuming sets a new deadline from that saved
value. Because the deadline is a wall-clock timestamp, time spent suspended or
powered off still counts and no background daemon is needed.

Local calendar days (`src/localtime.zig`) sit behind an injectable `LocalTime`
interface. `LocalTime.system` converts UTC epoch milliseconds with libc
`localtime_r` and computes the day number from the resulting local year, month,
and day rather than dividing Unix seconds by `86400` (which uses UTC). Local
midnight and the next midnight come from `mktime` with `tm_isdst = -1` on
today's and tomorrow's `00:00`, rather than adding 24 hours, so 23-hour
spring-forward and 25-hour fall-back DST days land on the real midnight.

### State transitions

The table covers actions on the Current task. Marking another task done,
deleting it, or reopening it from History never touches the timer; neither do
adding a task, editing a title, changing notes, or changing settings.

`start_focus` is refused when there is no Current task. `FocusExpired` and
`BreakExpired` are never stored: a running timer is expired once `now_ms`
reaches its deadline, and each action checks that inside its transaction.

| State | `switch_task` | `mark_done` | `toggle` | `start_focus` | `start_break` | `stop` | `delete_task` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `Idle` | Switch Current | Mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | No-op | Delete; clear Current |
| `FocusRunning` | Refused (stop focus first) | Stop timer; mark done; clear Current | → `FocusPaused` | No-op | Refused (stop focus first) | → `Idle` | Refused (stop focus first) |
| `FocusPaused` | Refused (stop focus first) | Stop timer; mark done; clear Current | → `FocusRunning` | No-op | Refused (stop focus first) | → `Idle` | Refused (stop focus first) |
| `FocusExpired` | Stop timer; switch Current | Stop timer; mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | → `Idle` | Stop timer; delete; clear Current |
| `BreakRunning` | Switch Current (break continues) | Mark done; clear Current (break continues) | → `BreakPaused` | → `FocusRunning` | No-op | → `Idle` | Delete; clear Current (break continues) |
| `BreakPaused` | Switch Current (break stays paused) | Mark done; clear Current (break stays paused) | → `BreakRunning` | → `FocusRunning` | No-op | → `Idle` | Delete; clear Current (break stays paused) |
| `BreakExpired` | Stop timer; switch Current | Stop timer; mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | → `Idle` | Stop timer; delete; clear Current |

## Storage

`src/sqlite.zig` holds hand-written `extern "c"` declarations for the 15
SQLite functions Kelou calls, linked against the system `libsqlite3`. Keeping
the declarations in one file avoids fetching `translate-c` for offline Arch and
Nix builds, and the adapter tests call every declared function to catch ABI
mismatches.

`src/store.zig` manages schema version 3 across three tables: `tasks` (id,
byte-bounded UTF-8 title, `created_at_ms`, and nullable positive
`completed_at_ms`), `notes` (`task_id` with `ON DELETE CASCADE`, 1 to 4096 byte
UTF-8 body, `created_at_ms`, and `updated_at_ms`), and a single-row `state`
table (`CHECK (id = 1)`) storing `current_task_id`, the timer columns,
focus/rest minute preferences, `motion_enabled` (`0` or `1`, default `1`), and
`southern_seasons` (`0` or `1`, default `0`). Indexes cover `notes(task_id)`
and `tasks(completed_at_ms)`. Migrating an older database runs 1 → 2 → 3 (or
2 → 3) inside one `BEGIN IMMEDIATE` transaction, stamping existing version 1
rows with the migration time from the injected clock so leftover unfinished
tasks show up in Todo. Table `CHECK` constraints enforce valid timer shapes,
settings flags, and note bounds in SQLite, and `Store.load` validates every
column before rendering. It returns `error.CorruptState` if Current is finished
or if a running or paused interval is not a whole number of minutes.
`Store.setSettings` validates durations and updates Focus, Break, and Seasons
together inside one `BEGIN IMMEDIATE` transaction without touching the timer.
The form remembers its opening values. Saving preserves changes another window
made to untouched fields. If the windows chose different new values for the
same field, Kelou rejects the entire save, closes the form, and reloads the
saved settings.
`Store.toggleMotion` flips the saved `motion_enabled` flag under the write lock
so each keypress counts even when two windows toggle motion between refreshes.

List queries (`listTodo`, `listCompletedBetween`, `listNotes`) take an
allocator and an explicit row limit; `latestNote` copies the newest note
(`updated_at_ms DESC, id DESC`) into a caller buffer with no allocation.
`apply` stores `mark_done` by writing `completed_at_ms` and clearing Current,
and `reopenTask` clears `completed_at_ms` back to NULL.

Kelou uses rollback-journal mode (`PRAGMA journal_mode = DELETE`) instead of
WAL so `kelou status` can open the database strictly `SQLITE_OPEN_READONLY`
without failing when no WAL `-shm` file exists. Every write runs inside
`BEGIN IMMEDIATE` and decides transitions from state read inside that
transaction; in rollback mode, two deferred transactions that read and then
upgrade to a write would collide with an immediate `SQLITE_BUSY` deadlock
without invoking `busy_timeout`. Write paths take an injected `clock.Clock` and
read the wall clock only after `BEGIN IMMEDIATE` acquires the write lock, so a
busy wait cannot decide a transition from a stale timestamp. `Transaction.begin`
rechecks `PRAGMA user_version` immediately after taking the write lock (while
schema migration uses `Transaction.beginMigration`), so an older binary cannot
write to a database upgraded by a newer release. Adding a task runs in one
atomic `addTask` transaction that makes it Current only when Current is empty.
Adding a task leaves the timer unchanged, including an expired break.
Adding and renaming refuse duplicate unfinished titles by comparing unfinished
rows in Zig with `task.titlesEqualFold` (ASCII, Latin-1, Latin Extended-A,
Greek, and Cyrillic case folds; accents stay distinct) instead of SQLite's
ASCII-only `COLLATE NOCASE`. Because SQLite reuses `INTEGER PRIMARY KEY` values
after deletes, `renameTask`, `applyToTask` (for switch, mark done, and delete),
and `reopenTask` check the expected `created_at_ms` (returning
`error.TaskChanged`; mark done and reopen also require the expected completion
state), and `editNote` and `deleteNote` check the expected `updated_at_ms`
(returning `error.NoteChanged`) so a reused ID or concurrent edit in another
window cannot silently overwrite or delete the wrong row. A refresh cancels a
task deletion if the selection, task identity, or title changes. The delete
statement also checks the confirmed title and requires an unfinished task,
so a rename or completion just before confirmation is safe.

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
- `kelou status --waybar`: one-shot Waybar JSON mode. Prints one JSON line
  (including the Current task's latest note in `tooltip`) and exits `0`, or
  prints nothing when idle or before the database exists. On a database error
  it writes the `Kelou: <reason>` error JSON line to stdout along with the
  stderr message and exits `1`. Both one-shot status commands read the clock
  after the last database read so time spent waiting for a lock counts toward
  the interval.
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
wake-ups. See `docs/decisions/0003-poll-instead-of-inotify.md`.

The watcher runs one 250 ms polling loop:

- `stat`s `kelou.db`. If missing, it closes any open handle and emits
  `{"text":"","tooltip":"","class":["idle"]}` once. If the device or inode
  changed, it closes and reopens so deletes and atomic replacements never pin
  it to an unlinked file.
- Checks `PRAGMA data_version` and reloads only when another connection wrote.
  `Store.load` rechecks `PRAGMA user_version` on every reload, so an in-place
  schema upgrade surfaces the out-of-date error at once.
- On transient `Busy` and `ReadOnlyRollback` errors, it keeps the last line and
  retries on the next poll. On persistent errors (unsupported `user_version`,
  corrupt database, or permission failure), it closes the handle, emits
  `class: ["error"]`, and retries every 250 ms until the issue clears.
- Renders JSON after each reload and whenever the rounded countdown changes.
  It writes only changed lines to stdout, handling partial writes, then sleeps
  up to 250 ms by polling stdout (`events = 0`). The watcher ignores `SIGPIPE`
  and treats `EPIPE` and `POLLERR`/`POLLHUP` on stdout
  as `error.BrokenPipe`, exiting cleanly with status `0` as soon as Waybar
  closes the pipe.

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

On Omarchy 4.5+, Omarchy Shell runs a command on an interval instead of reading
a stream, so its bar module polls `kelou status --waybar` every second with
`kelou open` and `kelou toggle` for clicks. Both `kelou status --waybar` and
the watcher build `tooltip` from the Current task title followed by `\n` and
the latest note, which renders as a line break on both Waybar and Omarchy Shell.

## TUI

Running `kelou` opens the terminal interface built on `libvaxis` (`src/tui.zig`,
`src/keymap.zig`, and `src/view.zig`). The TUI is the only command that creates
the data directory (`$XDG_DATA_HOME/kelou` or `~/.local/share/kelou`) and the
SQLite database. It creates the `kelou` directory with mode `0700` (and tightens
any existing group/other bits on startup without touching parent directories) so
the directory gates access to `kelou.db`. If opening the database fails on
startup, `runTui` reports the same message as `kelou status` and `kelou toggle`
via `commands.writeDbError` and exits `1`; other startup or terminal failures
print `kelou: cannot start: <error>` after `tui.run`'s defers restore the
terminal. After entering the alternate screen, it sets the terminal window title
to `Kelou` via `setTitle` so compositor rules and `kelou open` can find and
focus an open window.

Keys (letter shortcuts are case-insensitive; typing into an input keeps the case
you type):

- `j` / `k` or `Up` / `Down`: move selection across Current and Todo
- `Enter`: switch Current to the selected Todo task (refused while focus is active)
- `a`: add a task to Todo, or make it Current if there is no Current task
- `e`: rename the selected task in place
- `d`: mark the selected task done
- `x`: ask `Delete "<title>"? y/n`; only `y` deletes, any other key cancels
- `n`: open the notes view for the selected task (`j`/`k` move, `a` add, `e`
  edit, `x` delete with `y/n`, `Esc`/`q` back)
- `h`: open History (tasks completed before today, grouped by local day;
  `j`/`k` move, `Enter` reopen into Todo, `Esc`/`q` back)
- `Space`: start focus when idle, expired, or on a break; pause or resume focus
- `p`: pause or resume the active interval (focus or break)
- `b`: start a break
- `s`: stop the active timer
- `t`: open Settings (`Focus (min)`, `Break (min)`, and `Seasons`: `Northern`
  or `Southern`; `Tab`/`Up`/`Down` move, `Left`/`Right`/`Space` switch Seasons,
  `Enter` saves all three, `Esc` cancels)
- `m`: turn motion on or off for seasonal card particles, the heron's animation,
  and the drop pulse (persisted in SQLite, shows `Motion on` or `Motion off` in
  the message row)
- `q` or `Ctrl-C`: quit

The footer key hints wrap into fixed-capacity rows via pure functions in
`src/view.zig` (`fitMainHints`, `fitNotesHints`, `fitHistoryHints`) without
dropping any hint. Keys draw bold and labels dim, separated by three spaces. On
the main screen, Group A puts state-accurate timer keys (`Space/p pause` and
`s stop` during running focus; `Space/p resume` and `s stop` during paused
focus; `Space focus`, `p pause`, `s stop` during running break; `Space focus`,
`p resume`, `s stop` during paused break; `Space focus`, `b break`, `s stop`
when expired; `Space focus`, `b break` when idle), then `m motion`,
`t settings`, and `q quit` inline at the end; Group B starts on a new row with
`j/k move` through `h history`. At 80 columns this takes two rows in every timer
state; on narrower terminals the footer grows and the lists yield rows (with
Todo keeping priority over Done today). Notes and History use the same wrapper
with `Esc/q back` inline at the end. While a form or delete confirmation is open
(`new_task`, `edit_title`, `edit_settings`, `confirm_delete`,
`confirm_delete_note`), the footer replaces the underlying view's hints with
that mode's keys (`fitTitleInputHints`, `fitSettingsHints`,
`fitConfirmDeleteHints`) and inline `Ctrl-C quit`, with no hint line under the
form.

The main screen picks between two layouts via `view.chooseLayout`:

- **Full layout (60+ columns and 20+ rows).** Content is capped at 84 columns
  and centred. Row 0 shows `kelou` on the left and the local date on the right
  (formatted via the injected `localtime.LocalTime`). Below it sits a rounded
  timer card (`╭╮╰╯─│`, 7 interior rows or 9 at 28+ terminal rows) whose border
  and title take the state colour (`Ready`, `Focus`, `Break`, `Paused`,
  `Time's up`, or `Break over`). Running intervals append ` · until HH:MM`
  (24-hour local time via `view.formatUntilSuffix`) in the state colour without
  bold when the top border can fit it. When active or expired,
  `src/bigdigits.zig` renders the exact string from `timer.formatRemaining`
  (including `H:MM:SS` and `00:00`) in three-row heavy box-drawing glyphs beside
  the bold Current title and dim latest note (or the magenta prompt on expiry).
  The bottom interior row holds the drop progress bar (`view.computeDropsLayout`
  and `drawDropsBar`): one drop per minute (or the smallest step in 2, 3, 5, 10,
  15, or 30 minutes that fits), grouped in fives and aligned with the digits and
  `Ready` hint, with `●` for spent drops, `○` for the current drop (pulsing
  `●`/`○` every 500 ms while running, motion is on, and the terminal is
  focused), dim `·` for upcoming drops, and all `●` on expiry. `Ready` shows the
  title, note, and a dim duration hint instead of digits.
  `view.computeCardLayout` computes the card interior and occupied-cell
  rectangles in one place. Below the card, bold **Todo** and **Done today**
  headings show dim counts, indented items with `▌` on the selected row and dim
  green `✓` on completed tasks, and a centred dim-italic daily quote above the
  footer. When the quote is drawn and 8 rows fit between the card bottom and two
  rows above the quote, `src/heron.zig` draws the 23×8 quadrant-block heron and
  water bowl (`view.computeStageRect`): centred when no lists draw, or
  right-aligned with a 2-column margin when lists draw, narrowing list text to
  end at least 2 columns before the stage and hiding the stage if lists would
  have fewer than 24 columns. The heron hides in compact layout, subviews, and
  while forms or delete confirmations are open.
- **Compact layout (under 60 columns or 20 rows).** Falls back to the
  single-column layout (`Current`, progress bar, `Last note`, `Durations`,
  `Todo`, and `Done today`), using `▌` for selection, `✓` on completed tasks,
  and the same fitted key hints row.

Todo and Done today are loaded into a per-reload arena that resets on every
refresh, and selection stays on the same task id across reloads (clamping if
that task disappears). The timer card title and note, the compact `Current` and
`Last note` rows, Todo, Done today, History rows, and note lines (before their
timestamp) all cut to fit on a grapheme boundary and end with `…` through
`truncateWithEllipsis` into the per-frame render arena. Text that fits stays
unchanged. `src/season.zig` computes the calendar season (`winter`, `spring`,
`summer`, `autumn`) from the local month via `localtime.LocalTime` and the
`southern_seasons` setting, shifting Northern seasons by six months when
`Southern` is selected. `src/particles.zig` runs the seasonal particle field in
a fixed 48-slot array with no heap allocation, seeded once at startup from the
clock. Particles scale to about 5.5% of the card interior above the drop bar
(capped at 48), step on the existing 250 ms TUI tick, and filter through
`particles.drawableCell` against `CardLayout.occupied` so they never cover
digits, titles, notes, hints, or drops. `src/heron.zig` bakes its 46×16 sprite
frames into 23×8 quadrant-block grids at compile time. Each cell stores the
quadrant mask and colour in one byte and looks up its glyph when drawn.
Each timer state maps to a scene (`focus`, `rest`, `paused`, `idle`, `expired`).
While motion is on and the terminal is focused, `AppState.syncAnim` advances
a shared counter every 250 ms. The counter drives the heron and drop pulse
and resets on scene changes. The TUI enables DEC private mode 1004 (`\x1b[?1004h`)
for `focus_in`/`focus_out` events without enabling mouse tracking, and disables
it on exit and while handing the terminal to an external note editor. Particles
animate in Ready, Focus, Break, and expired states, freeze while Paused or
unfocused (assuming focused if the terminal never reports focus), hide when
motion is off (`m`) or in the compact layout, reset when the season, card
interior size, or motion toggle changes, and drop colours while keeping
characters under `NO_COLOR`. See
`docs/decisions/0005-seasonal-motion-on-the-tui-tick.md`.

History (`h`) opens with a dim `kelou › History` breadcrumb on row 0 aligned
with the main header. It loads up to 300 tasks completed before local midnight
(`Store.listCompletedBetween(0, todayStart, 300)`) into its own per-reload
arena and groups them by local day in `src/view.zig` (newest day first, with
`Yesterday` for the local day before today and `Fri 27 Nov` for earlier dates,
adding the year for other years). Each task row starts with `✓ ` styled like
Done today. When the limit is reached, it displays `Showing the latest 300`.
Pressing `Enter` reopens the selected task via `Store.reopenTask` so it returns
to Todo.

The daily quote (`src/quotes.zig`) is read only from the user's
`$XDG_CONFIG_HOME/kelou/quotes.txt` (default `~/.config/kelou/quotes.txt`,
resolved by `paths.quotesPath`). Kelou ships no built-in list and never creates
the file. On TUI start and on local midnight reloads, it reads at most 64 KiB
into a fixed buffer, skips blank, over-512-byte, or invalid UTF-8 lines, and
picks `dayNumber mod usable_count`. A missing, unreadable, or empty file shows
a dim path hint (`Add quotes to ~/.config/kelou/quotes.txt`); a file over
64 KiB shows `quotes.txt is over 64 KiB`. Waybar and `kelou status` never show
quotes.

The notes view (`n`) opens with a dim `kelou › <task title> › Notes` breadcrumb
on row 0 aligned with the main header and the note count (`No notes`, `1 note`,
`3 notes`) right-aligned on the same row; long task titles truncate with `…` so
the prefix, suffix, and count stay visible. It fetches the latest 100 notes by
`(created_at_ms, id)` and displays them oldest first, showing
`Showing the latest 100 notes` when older notes exist. On refresh the cursor
follows the note by ID. If the note changes or leaves the list, Kelou cancels
any pending deletion. A failed reload cancels pending task and note deletions
because the error replaces the confirmation prompt. Each note's first line
shows a right-aligned dim timestamp formatted from `updated_at_ms` by
`view.formatNoteTimestamp` (`today 14:02`, `yesterday 09:10`,
`Thu 4 Dec 09:15`, or `Thu 4 Dec 2025 09:15` for other years), omitted on narrow
rows that cannot fit the timestamp plus 10 columns of text. Adding or editing a
note writes to a `0600` temp file in
`$XDG_RUNTIME_DIR` (or `/tmp`), suspends `libvaxis` and restores cooked mode,
runs `$VISUAL` (then `$EDITOR`, then the first of `nvim`, `vim`, `vi`, or `nano`
on `$PATH`) through `sh -c '<editor> "$1"'` so `sh` parses quotes inside the
editor string while the temp path stays in `$1`, and re-enters raw mode and the
alt screen on exit. Editor commands over 4096 bytes are refused. Because
`vx.resetState` disables mode 2048 (`in_band_resize`) after `libvaxis`
uninstalled its `SIGWINCH` handler, the TUI re-enables detected terminal
features and mode 2048 when returning from the editor so subsequent resizes
keep arriving. Empty edits cancel, and unchanged edits return without writing
so viewing an older note does not bump its `updated_at_ms`; edits over 4 KiB,
invalid bytes, or a database replacement while the editor was open keep the
previous note, leave the temp file intact, and display its path on the message
line.

Because `libvaxis`'s event loop owns terminal reads, the TUI spawns one helper
thread that polls an `eventfd` with a 250 ms timeout and posts `.tick` and
`.quit` events into the `libvaxis` loop; shutdown wakes and joins it before
exit. On each `.tick`, the main loop checks the database file's device and inode
with `watch_linux.statDatabase` — reopening the store, cancelling any pending
form or sub-view, and showing `Database changed on disk; reloaded` if the file
was replaced or removed — then checks `PRAGMA data_version` and the local day
number. A write from another process or a change of day triggers a reload and
redraw. Between reloads, ticks redraw only the main screen with a running
timer or active animation. Input and resize events still redraw immediately.
Reloading reads `PRAGMA data_version` before calling `Store.load` and
publishes both together, so a commit between the two calls triggers another
reload on the next check. `drawAndRender` calls `vx.render` before returning
because `libvaxis` cells borrow the slices printed by `win.print` until render
flushes them. `Space` is sent as a `.space` action and resolved inside
`transition.decide` under the write lock, and renaming captures the target task
id and `created_at_ms` when the editor opens so an external task change cannot
overwrite a different row.

`SIGHUP` and `SIGTERM` (sent when a compositor closes the terminal window) run
an async-signal-safe handler that writes to the helper thread's `eventfd`. The
helper thread sets an atomic `quit_requested` flag before posting `.quit`, and
the main loop checks that flag after every event so a full event queue cannot
drop shutdown. Normal `defer`s leave the alternate screen and restore terminal
mode; `vaxis.Panic` handles terminal recovery on panics.

## Releasing

1. Open a release PR that bumps `.version` in `build.zig.zon`, updates the
   `VERSION=` example in `README.md`, and adds a `CHANGELOG.md` entry.
2. Merge the PR, then tag `vX.Y.Z` with the annotation `kelou X.Y.Z` and push
   the tag.
3. `.github/workflows/release.yml` checks that the tag matches `build.zig.zon`,
   builds a stripped PIE binary on Ubuntu 22.04 with
   `-Doptimize=safe -Dcpu=baseline` (for a glibc 2.35 baseline and any x86_64
   CPU), and publishes `kelou-<version>-x86_64-linux.tar.gz` and its `.sha256`
   to the GitHub release using that version's `CHANGELOG.md` entry as notes.
   Verify the checksum and `kelou --version`.
4. Update `pkgver` and `sha256sums` in `packaging/aur/kelou-bin/`, regenerate
   `.SRCINFO` (`makepkg --printsrcinfo > .SRCINFO`), push to the AUR, and
   commit the published `PKGBUILD` and `.SRCINFO` back to this repository so
   they match what is published.
5. Check that the Nix flake builds from the tag.
6. `install.sh` is generated by the `kelou-site` repository
   (`src/lib/install-script.ts`) with the newest version and its SHA-256
   pinned. Redeploy `kelou.org` with
   `cf pages deployments create kelou-site --branch shrek` so the site's
   changelog, version, and `install.sh` pick up the release, then check that
   `https://kelou.org/install.sh` pins the new version.
