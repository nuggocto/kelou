---
tags: [zig, project, kelou, pomodoro, terminal, sqlite, linux, waybar, omarchy]
created: 2026-11-20
updated: 2026-11-29
status: active
license: Apache-2.0
domain: kelou.org
---

# Kelou (刻漏)

A local Pomodoro timer in Zig. Pick one task in the terminal, jot down where
to start, then leave the terminal behind. Waybar shows the task and the time
remaining on whichever workspace you're using.

*Kèlòu* (刻漏) is a historical Chinese word for a water clock. The mascot is
a heron beside a brass water bowl, a single drop hanging from its beak.
The executable is `kelou`.

**Type:** personal daily tool, Linux first. Current build: `0.2.2`.

**First build:** `0.0.1`. Start a timer, close the TUI, switch workspaces and
watch the same timer count down beside the clock.

**Release:** first published as `0.1.0`. Each tagged release ships an x86_64
Linux binary tarball and checksum on GitHub, an update to `kelou-bin` on the
AUR, and the Nix flake.

## First useful day

```text
 kelou                                                                Sun 6 Dec

╭─ Focus · until 14:42 ────────────────────────────────────────────────────────╮
│                                                                              │
│      ╻ ┏━┓   ╻ ╻ ╺━┓                                                         │
│      ┃ ┣━┫ • ┗━┫ ┏━┛      Fix keyboard navigation                            │
│      ╹ ┗━┛ •   ╹ ┗━╸      Next: check Tab on an empty list.                  │
│                                                                              │
│                                                                              │
│    ● ● ● ● ●   ● ○ · · ·   · · · · ·   · · · · ·   · · · · ·                 │
╰──────────────────────────────────────────────────────────────────────────────╯
                                                           ▄▄█▙▄▄▄
  Todo  2                                                    ▜▌
  ▌ Write the import example                                ▗▛
    Reply to the packaging issue                          ▄▄▟█
                                                       ▗▟█████▘
  Done today  1                                        ▀▀▝▗▀▗         ▀▀▀▀▀▀▀▀
    ✓ Reproduce the empty-list bug                        ▐ ▐         ▀██████▀
                                                          ▟ ▟           ▄██▄

                             "One thing at a time."

 Space/p pause   s stop   m motion   t settings   q quit
 j/k move   Enter pick   a add   e edit   d done   x del   n notes   h history
```

1. Open `kelou`. Yesterday's unfinished task and last note are still
   there. No morning reset or planning form.
2. Select a task and press Space. Focus defaults to 25 minutes; breaks to 5.
   Change either duration in the TUI. The new defaults apply to the next
   interval and are remembered tomorrow.
3. Close the TUI and switch to the editor on another workspace. The bar
   still reads `18:42 · Fix keyboard navigation` and keeps counting down.
   Right-click to pause for an interruption; right-click again to resume.
4. At zero, the bar reads `Time's up · Fix keyboard navigation`. Finishing
   an interval does not finish the task. Start a break, start another focus
   interval, or leave the timer stopped.
5. Before leaving, add a note about the next step. If the work is finished,
   mark it done instead. Tomorrow it will be in History, with its notes.

## Tasks, notes and history

The main screen has **Todo**, **Current** and **Done today**. Todo lists
unfinished tasks oldest first, by creation time, with no manual reordering.
There can be many unfinished tasks, but only one Current task. Selecting a new
one returns the previous one to Todo with its notes intact. Switching tasks
during a focus interval requires ending that interval first, so the label on an
active timer can't silently move to another task.

Task titles are one line of valid UTF-8, 1 to 256 bytes after trimming outer
whitespace. Kelou rejects empty titles, ASCII control bytes (`< 0x20`, `0x7f`),
and Unicode line or paragraph separators (`U+2028`, `U+2029`). The TUI edits
titles in place and refuses anything invalid or longer than 256 bytes. Adding
or renaming a task refuses a title that matches an unfinished task
case-insensitively (ASCII, Latin-1, Latin Extended-A, Greek, and Cyrillic
letters; accents still count); finished titles can be reused, and reopening from
History stays allowed.

Notes belong to a task. Add, edit or delete individual notes; show the latest
one beneath Current and the latest 100 in the task view, with a notice when
there are more. Notes can span several lines, so the TUI opens them in
`$VISUAL`, then `$EDITOR`, then the first of `nvim`, `vim`, `vi`, or `nano` on
`$PATH`, and restores the screen when the editor exits. A note holds at most
4 KiB. If an edit comes back longer, the TUI keeps the previous text, shows an
error, and leaves the temporary file in place so nothing typed is lost. Pressing
`x` asks `Delete "<title>"? y/n`. Only `y` or `Y` deletes the task and its
notes; any other key cancels.

Marking a task done ends its focus interval and records its completion time.
Done today is a view of tasks completed on the local calendar date. Nothing
gets deleted at midnight. History groups completed tasks by local day, newest
day first. Pressing `Enter` reopens the selected task into Todo.

Kelou ships no built-in quotes, so users pick their own and there are no
copyright questions. Instead, the TUI reads
`$XDG_CONFIG_HOME/kelou/quotes.txt` (default `~/.config/kelou/quotes.txt`),
one quote per line, and never creates or writes that file. A usable line is
valid UTF-8, non-empty after trimming whitespace, and at most 512 bytes; Kelou
skips other lines.

Pick the daily quote with the local day number modulo the number of usable
lines. The local day number is the count of days from 1970-01-01 to today's
*local* date, computed from the year, month, and day that `localtime_r`
returns. Unix seconds divided by 86400 gives the UTC date and is wrong here.
The quote stays put across restarts and advances at local midnight. An open TUI
wakes at the next local midnight to reload the quote and Done today. It finds
that moment with `mktime` on tomorrow's 00:00, not by adding 24 hours, because
DST days last 23 or 25 hours.

Kelou reads `quotes.txt` on TUI start and on the midnight reload into a fixed
64 KiB buffer. If the file is missing, unreadable, or has no usable lines, the
TUI shows a dim hint (`Add quotes to ~/.config/kelou/quotes.txt`, using the
resolved path shortened with `~` under `$HOME`). If the file is over 64 KiB,
the TUI shows no quote and the dim warning `quotes.txt is over 64 KiB`. Waybar
and `kelou status` never show quotes.

## One timer, two views

| Command | Use |
| --- | --- |
| `kelou` | Open the TUI to manage tasks, notes, durations and the timer. |
| `kelou status` | Print the current task and timer once, for a shell or another bar. |
| `kelou status --waybar` | Print one line of Waybar JSON once, with the note tooltip, or nothing when idle. |
| `kelou status --waybar --watch` | Stream one line of Waybar JSON whenever the displayed state changes. |
| `kelou toggle` | Pause or resume the active interval. Do nothing when idle or expired. |
| `kelou open` | Focus the open Kelou window on Hyprland, or open Kelou in the default terminal. |

`kelou status` prints the same text as the Waybar `text` field followed by a
newline, and prints nothing when idle. `kelou status --waybar` prints one
Waybar JSON line (including the latest note in `tooltip`), or nothing when idle
or before the database exists; on a database error it prints the `Kelou: <reason>`
error JSON line on stdout along with the error message on stderr and exits 1.
Both one-shot forms exit 0 on success or 1 with a message on stderr when they
can't read the database. `kelou toggle` exits 0 when it
changes the timer and also when it has nothing to do: idle, expired, or no
database yet. It exits 1 with a message if the database stays busy past the
timeout or has a schema it doesn't support. The watcher never exits because
of a database error (see below).

### TUI controls

Default single-key bindings in the main view (vim navigation alongside arrow
keys):

| Key | Action |
| --- | --- |
| `j` / `k`, `Up` / `Down` | Move selection |
| `Enter` | Make selected task Current (or reopen from History) |
| `Space` | Start focus when idle, expired or on a break; pause or resume a focus interval |
| `p` | Pause or resume the active interval, focus or break |
| `b` | Start a break |
| `s` | Stop the active timer |
| `d` | Mark the selected task done |
| `a` | Add a task |
| `e` | Edit the selected task's title in place |
| `x` | Delete the selected task |
| `n` | View and edit notes for the selected task |
| `t` | Open Settings: Focus (min), Break (min) and Seasons (Northern or Southern) |
| `m` | Turn motion on or off: seasonal particles, heron animation, and drop pulse (remembered) |
| `h` | Open History |
| `q`, `Ctrl-C` | Quit |

`a` adds a task to Todo; if there is no Current task, the new task becomes
Current.

In Settings (`t`), `Tab`, `Up` and `Down` move between Focus, Break and
Seasons. `Left`, `Right` or `Space` switch Seasons between Northern and
Southern. `Enter` saves all three settings and `Esc` cancels. Focus and break
durations still validate as whole numbers from 1 to 180 minutes.

Letter shortcuts work in either case, so Shift and Caps Lock don't matter.
Typing a title or note keeps the case you type.

### Layout

The TUI uses the **full layout** when the terminal is at least 60 columns wide
and 20 rows tall. On smaller terminals it falls back to the **compact layout**:
the single-column layout with no card and no seasonal motion, still using the
fitted key hints row at the bottom.

In the full layout, content is capped at 84 columns and centred horizontally:

- **Header row.** `kelou` dim on the left and the local date dim on the right
  (for example `Sun 6 Dec`).
- **Timer card.** A rounded box (`╭╮╰╯─│`) whose border and top-left title take
  the state colour: `Focus`, `Break`, `Paused`, `Time's up`, or `Ready` (dim)
  when idle. While running, the title appends ` · until HH:MM` (24-hour local
  time) in the state colour without bold (`Focus · until 14:42`,
  `Break · until 14:47`), omitted when paused, expired, idle, or when the border
  cannot fit it. Interior height is 7 rows, or 9 rows when the terminal has 28
  or more rows.
  - While an interval is running or paused, the countdown renders in three-row
    digits built from heavy box-drawing characters in the state colour. The
    digits draw the exact string the shared countdown formatter produces,
    including the `H:MM:SS` form for an hour or more (up to `3:00:00`), so the
    card and the bar always agree. Beside the digits sit the Current title in
    bold and the latest note dim below it.
  - The last interior row holds a **drop progress bar** aligned with the digits
    and `Ready` hint: one drop per minute (or the smallest step in 2, 3, 5, 10,
    15, or 30 minutes whose drops fit the row), grouped in fives. Spent drops
    draw `●` in the state colour, the current drop draws `○` in the state colour
    (pulsing `●`/`○` every 500 ms while running, motion is on, and the terminal
    is focused; still `○` while paused), upcoming drops draw dim `·`, and
    expired intervals draw every drop full `●` without pulsing.
  - `Ready` shows the Current title, the latest note, and a dim hint on the
    bottom interior row using the saved durations (`Space starts a 25 min focus
    · b a 5 min break`), with no digits.
  - `Time's up` shows `00:00` and, under the title, `b for a break, Space for
    another focus` in magenta.
  - When Current is selected, its title is blue and bold with a blue `▌` in
    front.
  - When there is no Current task, the `Ready` card keeps the placeholder
    `No current task. Press a to add one.`
- **Sections.** `Todo` and `Done today` headings are bold, each followed by a
  dim item count. Items are indented. The selected row draws a blue bold `▌`
  and blue bold text. Done items begin with a dim green `✓`. The existing
  truncation notices (`Showing the latest ...`) stay as they are.
- **Quote.** Centred, dim italic, near the bottom above the footer (or the
  existing `Add quotes to ...` hint or over-64 KiB warning).
- **Key hints footer.** Shows every key that applies in two groups, wrapping at
  hint boundaries instead of dropping hints. Each key is bold and its label is
  dim, separated by three spaces.
  - Group A starts on row 1 with the state keys, then `m motion`, `t settings`,
    and `q quit` inline at the end:
    - Running focus: `Space/p pause`, `s stop`.
    - Paused focus: `Space/p resume`, `s stop`.
    - Running break: `Space focus`, `p pause`, `s stop`.
    - Paused break: `Space focus`, `p resume`, `s stop`.
    - Expired: `Space focus`, `b break`, `s stop`.
    - Idle: `Space focus`, `b break`.
  - Group B starts on a new row: `j/k move`, `Enter pick`, `a add`, `e edit`,
    `d done`, `x del`, `n notes`, `h history`.
  - At 80 columns the main footer fits in two rows in every timer state. On
    narrower terminals the footer wraps onto more rows and the lists yield
    vertical space, keeping Todo ahead of Done today. The message row stays
    directly above the footer.
  - Notes (`a add`, `e edit`, `x del`, `j/k move`, `Esc/q back`) and History
    (`Enter reopen`, `j/k move`, `Esc/q back`) use the same inline wrapper.
  - While a form or delete confirmation is open, the footer replaces the
    underlying view's hints with that mode's keys (`Enter save`, `Esc cancel`,
    `Ctrl-C quit` for New task / Edit title; `Tab/↑↓ next`, `←/→/Space switch`,
    `Enter save`, `Esc cancel`, `Ctrl-C quit` for Settings; `y delete`,
    `any other key cancel`, `Ctrl-C quit` for delete confirmations), using the
    same inline wrapper with no hint row under the form.
- **Notes view.** Opens with a breadcrumb header `kelou › <task title> › Notes`
  and the note count on the right. Each note shows a dim timestamp on the right
  formatted from `updated_at_ms`: `today 14:02`, `yesterday 09:10`,
  `Thu 4 Dec 09:15`, adding the year for earlier years.
- **History view.** Opens with the header `kelou › History`. Tasks group under
  day headings: `Yesterday`, then `Thu 4 Dec`, adding the year for earlier
  years (`Today` never appears because History only lists tasks completed
  before today). Each task row begins with `✓`.

### Seasons

The active season comes from the local calendar date and the Seasons setting.
Northern (the default) maps Dec–Feb to winter, Mar–May to spring, Jun–Aug to
summer, and Sep–Nov to autumn. Southern shifts by six months: Dec–Feb summer,
Mar–May autumn, Jun–Aug winter, and Sep–Nov spring. The TUI checks the season
again at local midnight alongside the quote and Done today.

Particles move only inside the timer card interior, above the drop bar row,
and only in empty cells. They never draw over the digits, task title, note, or
drops. There are at most 48 particles, scaled to about 5.5% of the interior
cells. Every particle draws dim, except summer fireflies at their brightest.

| Season | Characters | Colours | Motion |
| --- | --- | --- | --- |
| Winter | `* · •` | default (7), some cyan (6) | slow fall, slight drift |
| Spring | `° ' ,` | magenta (5), some green (2) | fall with a sideways flutter |
| Summer | `· •` | yellow (3) | fireflies drift upward and fade |
| Autumn | `, ~ '` | yellow (3) and red (1) | fall while swaying |

Particles animate during `Ready`, `Focus`, `Break`, and `Time's up`. They
freeze in place while `Paused` and hide when motion is off (`m`). Updates stop
while the terminal reports lost focus (libvaxis `focus_out`/`focus_in`, where
the terminal supports it). The compact layout draws no particles.

Motion steps on the existing 250 ms TUI tick with no extra wake-ups and no
per-tick allocation. Randomness comes from an injected seeded generator so
tests can replay any sequence. See
`docs/decisions/0005-seasonal-motion-on-the-tui-tick.md`. Under `NO_COLOR`,
particles keep their characters and drop their colours.

### The heron

Below the timer card in the full layout sits a 23×8 quadrant-block stage showing
the heron beside its water bowl, baked at compile time from 46×16 sprites. Five
scenes track the timer state:

| State | Motion on | Motion off |
| --- | --- | --- |
| Focus running | Stands beside the bowl; a drop hangs from its beak and splashes into the water | Static standing pose |
| Break running | Rests on one leg, lifting its foot as the bowl ripples | Static one-leg pose |
| Paused | Tucked asleep on one leg with rising `z z Z` | Static tucked pose with one `z` |
| Idle (`Ready`) | Settled asleep beside the bowl with rising `z z Z` | Static resting pose with one `z` |
| Expired (`Time's up` / `Break over`) | Head up, alert, with a blinking `!` | Static alert pose with `!` |

The heron advances on the existing 250 ms TUI tick while motion is on (`m`) and
the terminal is focused, and resets to frame 0 when the scene changes.

The stage occupies 8 rows ending 2 rows above the quote row, and draws only when
the quote is drawn and the stage clears the card's bottom border. When neither
list draws, the stage sits centred horizontally; when Todo or Done today draws,
it sits right-aligned with a 2-column margin inside the content area, narrowing
list text to end at least 2 columns before the stage (truncating with `…`) and
hiding the stage if lists would have fewer than 24 columns of text. The stage
hides in the compact layout, Notes, History, and while any form or delete
confirmation is open.

### Colours

The TUI uses only the terminal's 16 ANSI palette indices (never RGB), so it
follows the active terminal theme with no theme files or colour config. If
`NO_COLOR` is set and non-empty, Kelou emits no colours and keeps only bold,
dim, and italic.

| Element | Style |
| --- | --- |
| Card border, title, big digits, and compact state | Focus running: red (1). Break running: green (2). Paused (either phase): yellow (3). Time's up / Break over: magenta (5). Ready / Idle: dim. Card title and compact state are bold (except Ready / Idle); running ` · until HH:MM` uses the state colour without bold. |
| Drop progress bar (full layout) | Spent `●` and current `○` (pulsing `●`/`○` while running with motion on and focus): state colour. Upcoming `·`: dim. |
| Selection cursor `▌` and selected row (Current title, Todo, Notes, History) | Blue (4), bold |
| Section headings (`Todo`, `Done today`) | Bold heading, dim count |
| Header (`kelou`, local date, Notes/History breadcrumbs) | Dim |
| Key hints row | Bold key, dim label |
| Footer message row | Yellow (3), bold for delete confirmations (`y/n`); red (1), bold for other messages |
| Done items (`✓` and title) | Green (2), dim |
| Daily quote | Dim italic (no colour) |
| Seasonal particles | As in the Seasons table; dim except summer fireflies at their brightest |
| Heron stage | Body: default foreground (dim while asleep). Bill and legs: yellow (3). Bowl: yellow (3), dim. Water, drops, and splashes: cyan (6). `z`/`Z`: dim. `!`: magenta (5), bold. |

In the compact layout, a one-row progress bar sits directly under Current while
an interval is running or paused: elapsed cells draw `━` in the state colour
(default foreground under `NO_COLOR`), and remaining cells draw dim `─`, using
the same remaining time as the countdown clock.

### Storage

Use system SQLite through its C interface, with the `extern fn` declarations
written by hand in one adapter module. Kelou calls about 15 SQLite functions,
and hand-written declarations avoid fetching the `translate-c` package.
Zig 0.17.1 no longer has `@cImport`. See
`docs/decisions/0001-hand-written-sqlite-bindings.md`.

Both views read the same file: `$XDG_DATA_HOME/kelou/kelou.db`, defaulting to
`~/.local/share/kelou/kelou.db`. The TUI creates it on first launch.
`kelou status` and `kelou toggle` never create it. Store tasks and completion
times, task notes, duration preferences and one timer record.

Every connection sets `PRAGMA busy_timeout=2000` and `PRAGMA foreign_keys=ON`.
Use rollback-journal mode, so `kelou status` can open the file strictly
`SQLITE_OPEN_READONLY` without failing on missing WAL `-shm` files. Every
write runs in `BEGIN IMMEDIATE`. In rollback mode, two deferred transactions
that each read and then write can collide: SQLite fails one with
`SQLITE_BUSY` straight away, without calling the busy handler, to avoid a
deadlock. A TUI action and a right-click `kelou toggle` at the same moment
would hit exactly that. Inside the transaction, read the current task and
timer, decide the transition, write it and commit. Never decide from the
TUI's cached copy. Every write transaction rechecks `PRAGMA user_version`
after acquiring the lock, and task/note edits and deletes check the row's
timestamp (`created_at_ms` for tasks, `updated_at_ms` for notes) so a reused
row ID or concurrent edit is refused.

Track the schema with `PRAGMA user_version`, starting at 1 in `0.0.1`. Keep
schema version 1 minimal (Current task, duration preferences, and timer state)
so adding Todo, notes, and completion history bumps `user_version` to 2 and
exercises the migration path on real data. The TUI migrates an older database
in one transaction when it opens. `kelou status` and `kelou toggle` never
migrate. A database file whose `user_version` is 0 (created by the TUI before
its first migration commits) counts as not created yet: `kelou status`,
`kelou toggle`, and the watcher treat it like a missing file. If `user_version`
is older (greater than 0), they report "open kelou to upgrade the database". If
it's newer, they report that this binary is out of date. A Waybar watcher left
running after a package upgrade hits the second case and recovers when Waybar
restarts.

Schema version 2 adds `created_at_ms` and `completed_at_ms` (NULL while
unfinished, positive when done) to `tasks`, plus a `notes` table (`task_id`
cascading on delete, 1 to 4096 byte UTF-8 body, `created_at_ms`, and
`updated_at_ms`) and indexes on `notes(task_id)` and `tasks(completed_at_ms)`.
Migrating from version 1 stamps existing tasks with the migration time, so any
unfinished tasks left over from version 1 appear in Todo. The Current task
cannot be completed.

Schema version 3 adds `motion_enabled` (`0` or `1`, default `1`) and
`southern_seasons` (`0` or `1`, default `0`) to `state`, each with a `CHECK`
constraint. The TUI migrates 2 → 3 (and 1 → 2 → 3) in one transaction when it
opens. `kelou status`, `kelou toggle`, and the watcher keep their existing
older/newer schema behaviour: they never migrate, report "open kelou to upgrade
the database" on an older schema, and report that this binary is out of date on
a newer schema.

### The watcher

`kelou status --waybar --watch` keeps one read-only connection open, because
`PRAGMA data_version` only reports changes made by other connections on that
same connection. Each read is a short transaction. The watcher never holds a
read lock between wake-ups, so writers don't wait on it. See
`docs/decisions/0003-poll-instead-of-inotify.md`.

- The watcher polls every 250 ms and emits a line only when the JSON output
  changes. It sleeps by polling stdout (`events = 0`) with a 250 ms timeout so
  a closed Waybar pipe wakes it with `POLLERR`/`POLLHUP` and exits 0 even while
  idle or paused.
- On each poll it `stat()`s `kelou.db`. Before the file exists, or while a
  newly created file still has `user_version` 0, it closes any open handle and
  emits `idle`, picking up the first session without a Waybar restart and
  without flashing an upgrade error while the TUI commits its initial schema.
- When `kelou.db` is present, it compares the file's device and inode against
  the open handle and closes and reopens if they differ. That handles deletion
  and atomic replacement without staying pinned to an unlinked inode.
- With the handle open, it checks `PRAGMA data_version` and reloads only when
  another connection wrote. Every reload rechecks `PRAGMA user_version` so an
  in-place schema upgrade surfaces the out-of-date error at once.
- On transient errors (`SQLITE_BUSY` or `SQLITE_READONLY_ROLLBACK`, a hot
  journal left by a crashed writer that only a writer can roll back), it keeps
  its last output and retries on the next poll.
- On persistent errors (unsupported `user_version`, corrupt database, or
  unreadable permissions), it closes the handle, emits the `["error"]` payload
  with a short reason, and retries on each poll so it recovers when the issue
  clears.

The open TUI also polls `PRAGMA data_version` every 250 ms so external
`kelou toggle` writes appear promptly even while paused or idle.

### Time

The timer record is one of three shapes:

- Idle.
- Running: the phase (focus or break), the deadline and the interval's
  duration.
- Paused: the phase, the remaining time and the interval's duration.

Store times as UTC Unix epoch milliseconds in `i64`, which survives suspend
and reboot. Whole seconds would lose up to a second on every pause. The
interval's own duration has to be in the record. Durations can change in the
TUI while an interval runs, and the change applies only to the next interval.

Remaining time is `deadline - now`, clamped to `[0, interval duration]` in
case NTP moves the clock backwards. Pause replaces the deadline with the
remaining time; resume computes a new deadline from it. Render the countdown
from the deadline instead of writing a decrement to SQLite every second. Sleep
counts as elapsed time. If both views were closed when the timer expired,
reopening either shows `Time's up`. No timer daemon or terminal left running
is required.

Both views format remaining time with the same function from the shared core.
It rounds up to whole seconds, so a new 25-minute interval shows `25:00` and
`00:00` never appears: the next display is `Time's up`. Show `MM:SS` under an
hour and `H:MM:SS` from an hour up. Focus and break durations each range from
1 to 180 minutes.

Local calendar days (for **Done today** and the daily quote) come from libc
`localtime_r` and `mktime`. libc is linked anyway for SQLite.

### Timer and task state transitions

The table covers actions on the Current task. Marking another task done,
deleting it or reopening it from History never touches the timer. So do
adding a task, editing a title, changing notes and changing durations.

`start_focus` is refused when there is no Current task, so every focus
interval has a task. `FocusExpired` and `BreakExpired` are never stored. A
running timer is expired once `now` reaches its deadline, and each action
checks that inside its transaction.

| State | `switch_task` | `mark_done` | `toggle` | `start_focus` | `start_break` | `stop` | `delete_task` |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `Idle` | Switch Current | Mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | No-op | Delete; clear Current |
| `FocusRunning` | Refused (stop focus first) | Stop timer; mark done; clear Current | → `FocusPaused` | No-op | Refused (stop focus first) | → `Idle` | Refused (stop focus first) |
| `FocusPaused` | Refused (stop focus first) | Stop timer; mark done; clear Current | → `FocusRunning` | No-op | Refused (stop focus first) | → `Idle` | Refused (stop focus first) |
| `FocusExpired` | Stop timer; switch Current | Stop timer; mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | → `Idle` | Stop timer; delete; clear Current |
| `BreakRunning` | Switch Current (break continues) | Mark done; clear Current (break continues) | → `BreakPaused` | → `FocusRunning` | No-op | → `Idle` | Delete; clear Current (break continues) |
| `BreakPaused` | Switch Current (break stays paused) | Mark done; clear Current (break stays paused) | → `BreakRunning` | → `FocusRunning` | No-op | → `Idle` | Delete; clear Current (break stays paused) |
| `BreakExpired` | Stop timer; switch Current | Stop timer; mark done; clear Current | No-op | → `FocusRunning` | → `BreakRunning` | → `Idle` | Stop timer; delete; clear Current |

## Rules the implementation must preserve

- Only the user finishes a task or starts the next interval. Reaching the
  deadline changes what the views display; it does not change the task or
  start a break.
- All forms of `kelou status` are read-only. Before the first TUI launch,
  they show idle without creating a database. The watcher can then pick up
  the first session without a Waybar restart. A bar click that changes state
  runs a separate command, `kelou toggle`, which never creates the database
  either.
- Both views calculate time remaining from the same saved deadline and format
  it with the same function. A running timer counts time spent asleep; a
  paused timer keeps its saved time even if every Kelou process exits.
- A focus interval always has a Current task, and that task stays Current
  until the interval stops.
- Every state change is decided inside one `BEGIN IMMEDIATE` transaction,
  from state read in that transaction.

## Waybar

Place `custom/kelou` beside `clock` in `modules-center`. Emit JSON with
`text`, `tooltip` and `class`, so the user's theme controls the colours.
Serialize it with `std.json.Stringify` as one line. Waybar's `"escape": true`
only escapes Pango markup, and it can't repair invalid JSON.

| State | `text` | `class` |
| --- | --- | --- |
| Idle | empty, so Waybar hides the module | `["idle"]` |
| Focus running | `18:42 · Fix keyboard navigation` | `["focus", "running"]` |
| Focus paused | `Paused · 18:42 · Fix keyboard navigation` | `["focus", "paused"]` |
| Focus expired | `Time's up · Fix keyboard navigation` | `["focus", "expired"]` |
| Break running | `Break · 04:12` | `["break", "running"]` |
| Break paused | `Paused · Break · 04:12` | `["break", "paused"]` |
| Break expired | `Break over` | `["break", "expired"]` |
| Database error | `Kelou: ` and a short reason | `["error"]` |

Waybar accepts `class` as an array of strings. Each state sets its phase and
its status as two classes. One CSS rule such as `#custom-kelou.paused` styles
both paused states, and `#custom-kelou.break.paused` targets one.

The tooltip holds the full Current title, with its latest note on the next
line. It's empty when there's no Current task. Waybar's man page says to
separate tooltip lines with `\r`. Notes can span several lines, so check on a
real Waybar whether a `\n` escape in the JSON string also works, and use
whichever does.

Kelou emits the full title and leaves truncation to Waybar's `max-length`,
which counts characters, so it never splits UTF-8. The time comes first, so
truncation only cuts the end of the title.

`kelou open` handles left-click: on Hyprland it parses `hyprctl clients -j`
and focuses an existing `Kelou` window; otherwise it launches the running
`kelou` binary in the default terminal via `xdg-terminal-exec` (or
`$TERMINAL -e <kelou>` when set). The proposed Waybar module:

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

Waybar doesn't restart an `exec` process that dies unless `restart-interval`
is set. Kelou's watcher shouldn't die, but the setting brings it back if it
does.

Waybar must be able to find `kelou` on its `PATH`. When Waybar runs as a
systemd user service (for example under `uwsm`), `~/.local/bin` may be missing
from its environment, so use the full path `/home/<user>/.local/bin/kelou` in
`exec`, `on-click`, and `on-click-right`.

Omarchy 4.5 uses Omarchy Shell instead of Waybar. Its command modules run a
command on an interval rather than reading a stream, so the example polls
`kelou status --waybar` every second with `kelou open` and `kelou toggle` for
clicks, and never reads the `--watch` stream. One-shot `--waybar` prints one
JSON line per run and prints nothing when idle, because Omarchy Shell shows raw
JSON when given an empty `text`.

Ship the snippet as an example; the package should not overwrite anyone's bar
layout. The TUI works on its own without Waybar, Hyprland, or Omarchy.

## Verification: wake up after the deadline

After notes land in `0.0.2`, try this on a Linux desktop:

1. Make `Fix keyboard navigation` Current. Add the note `Check Tab on an empty list.`
   Start a two-minute focus interval.
2. Close the TUI, stop Waybar and suspend the machine for at least three minutes.
3. Wake the machine and start Waybar **before** opening the TUI. Expect
   `Time's up · Fix keyboard navigation`, with the note in the tooltip.
4. Open the TUI. The task should still be Current, the note unchanged, and
   no break running. Start a break by hand and check that both views show it.

## Roadmap

| Phase | Deliverable | It counts when… |
| --- | --- | --- |
| 1. Timer across workspaces (`0.0.1`) | Zig 0.17.1 package, hand-written SQLite bindings, versioned schema, libvaxis TUI, Current task, editable focus/break durations, pause/resume and a Waybar watcher. | Close the TUI, restart the bar midway through focus, then reopen the TUI. Both agree on the task and deadline. |
| 2. Daily workflow (`0.0.2`) | Todo, task notes, Done today, History and daily quotes. | A `0.0.1` database opens with its Current task and timer intact. Reopen yesterday's completed task with its notes intact. Midnight changes the quote and today's list without disturbing a running timer. |
| 3. Linux release (`0.1.0`) | GitHub release with an x86_64 binary tarball and checksum, `PKGBUILD` for the AUR package `kelou-bin`, flake package, and a Waybar example and an Omarchy Shell example. | On Arch, install `kelou-bin` from the AUR, and install through Nix, following the README. Run the release binary from its tarball. On native Arch with Hyprland and on Omarchy, open the TUI from the bar and pause from another workspace. |
| 4. TUI design (`0.2.0`) | Rounded timer card with big digits, centred 84-column full layout and compact fallback, fitted key hints, Settings with Seasons, seasonal card motion, and Notes/History timestamps and headers. | At 80×24 the full layout shows the card and every key hint, in two rows, with none cut or dropped. Switching Seasons to Southern in December shows fireflies instead of snow, and the setting survives a restart. `m` turns motion off and that also survives a restart. |

The first release is done when it can carry a real day's work without a
second timer, a scratch file for the next step, or a terminal kept visible.

## Zig technical constraints

- Pin Zig 0.17.1 in `mise.toml` and as `minimum_zig_version` in
  `build.zig.zon`; develop/test in `debug` and ship optimized `safe` binaries.
- Run Zig through mise tasks defined in `mise.toml`, so every command uses the
  pinned 0.17.1. A bare `zig` on Arch is the system package, which works while
  `zig version` is exactly 0.17.1, but moves to new versions over time and
  `minimum_zig_version` only rejects compilers that are too old. The tasks:

  | Task | Runs |
  | --- | --- |
  | `mise run fetch` | `zig build --fetch=all` |
  | `mise run fmt` | `zig fmt --check build.zig build.zig.zon src tests` |
  | `mise run test` | `zig build test`, then `zig build test -Doptimize=safe` |
  | `mise run build` | `zig build` |
  | `mise run release` | `zig build -Doptimize=safe` |
  | `mise run install` | `zig build -Doptimize=safe --prefix "$HOME/.local"` |
- Installed release binaries strip debug info by default to keep the binary
  small (`-Dstrip=false` keeps debug info; runtime safety checks are
  unaffected). Test binaries keep debug info.
- Use `std.heap.SafeAllocator` in debug/test runs, `std.testing.allocator` in
  unit tests and `std.heap.c_allocator` in release builds, since libc is
  linked anyway. Every input has a fixed bound, so the watcher can use fixed
  buffers and allocate nothing per tick.
- Confine every SQLite C pointer to the adapter module. Link system
  `libsqlite3` and libc. Define `SQLITE_TRANSIENT` by hand as the destructor
  value `-1` and use it for bound slices. Pair `sqlite3_close` and
  `sqlite3_finalize` with `defer`/`errdefer`.
- Build the TUI on libvaxis. Its tagged releases (latest `v0.5.1`) target
  Zig 0.13. Its `main` branch declares `minimum_zig_version = "0.17.0"`
  (checked 2026-11-28), so pin a `main` commit by hash with
  `zig fetch --save`. libvaxis pulls in `uucode` as a lazy dependency.
  The TUI must restore the terminal on SIGHUP and SIGTERM (closing the
  terminal window) and handle resizes. See
  `docs/decisions/0002-libvaxis-for-the-tui.md`.
- Enforce the bounds above: `quotes.txt` at most 64 KiB, quote lines at most
  512 bytes, task titles at most 256 bytes, notes at most 4 KiB, durations 1 to
  180 minutes. Refuse input over a bound or warn/skip as described. Never
  truncate silently.
- Keep the core pure. Given the stored timer, the task state, an action and
  `now`, it returns the new state or a refusal. The clock, local-time
  conversion, the database and the watcher platform sit behind small
  interfaces, so tests can run the real core against a simulated clock and
  replay any seed.

## Testing

- Core: every cell of the transition table, remaining-time maths and rounding
  with an injected clock (including a clock that jumps backwards), and local
  day boundaries and the quote index under a fixed `TZ`. Tests set `TZ` and
  call `tzset`, because `localtime_r` reads the environment.
- Model test: seeded random sequences of actions and clock steps, checking
  the invariants. There is only one Current task, a focus interval always has
  a Current task, a paused timer's remaining time never changes, and remaining
  time stays within `[0, interval duration]`. A failing seed must replay
  exactly.
- SQLite adapter: integration tests against a temporary `XDG_DATA_HOME`.
  `kelou status` and `kelou toggle` create nothing before the first TUI
  launch. A concurrent `kelou toggle` and TUI write both succeed or report
  busy, and never leave a half-written state. An older schema migrates and a
  newer one is refused.
- Binaries: run the built `kelou status`, `kelou toggle` and the watcher
  against a temporary data directory and check their output and exit codes.

## Packaging

- Zig is not backward compatible, so the flake pins Zig 0.17.1 through a pinned
  nixpkgs or zig-overlay.
- Only the flake builds from source, so it builds offline by fetching libvaxis
  and `uucode` at their pinned hashes through a generated dependency lock.
- **Release binary:** a GitHub Actions workflow runs only when a `v*` tag is
  pushed. It builds `kelou` with `-Doptimize=safe` (stripped) on Ubuntu LTS, so
  it links an older glibc and runs on current Arch and Ubuntu. It uploads
  `kelou-<version>-x86_64-linux.tar.gz` (the binary, `LICENSE`, `README.md`)
  and its `.sha256` to the GitHub release, with notes taken from that version's
  CHANGELOG entry. The binary links system SQLite dynamically, so `sqlite`
  (`libsqlite3`) must be installed. The PR workflow stays as it is.
- **AUR package:** the `PKGBUILD` lives in the repo under
  `packaging/aur/kelou-bin/`, and the AUR repository is a copy of that folder
  plus a `.SRCINFO` generated with `makepkg --printsrcinfo`. `kelou-bin`
  installs the release binary, checks its sha256, sets `provides=(kelou)` and
  `conflicts=(kelou)`, depends on `sqlite`, lists `xdg-terminal-exec` as
  optional for `kelou open`, and sets `license=('Apache-2.0')`.
- **Release order:** bump the `VERSION=` download example in `README.md` as
  part of the release PR, merge the release PR, tag `vX.Y.Z`, wait for the
  release workflow to publish the binary, update `pkgver` and the sha256 in
  `packaging/aur/kelou-bin/`, push it to the AUR, commit and push the updated
  `PKGBUILD` and `.SRCINFO` back to this repo so it matches what is published,
  then check the flake builds from the tag.
- **Omarchy:** check on a separate machine running Omarchy, using the README's
  Omarchy Shell example.

## Landing page: `kelou-site`

`kelou-site` is the planned home for the website, separate from the Zig
application. Build a single static page with Astro and host it on Cloudflare
Pages, served at `kelou.org`.

Show the heron beside a screenshot of one task in both the TUI and Waybar. The
Download section links to the latest GitHub release and gives Arch and Nix
install instructions. The Changelog lists dated releases, each linked to its
GitHub tag.

## Art brief: the heron at the water clock

For the landing page, picture a heron bending its neck over a shallow brass
bowl. A single drop hangs between its beak and the water. A small Waybar
icon could use just the pointed bill and the drop in one colour, with the
task and timer still readable beside it.
