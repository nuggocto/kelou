# Changelog

## 1.0.4 - 2026-12-16

Kelou can now manage a Waybar badge you installed by hand.

- Run `kelou setup waybar` to check your existing import, stylesheet and five icons.
- If they match, run `kelou setup waybar --adopt` to back up your stylesheet and mark the import in place.
- Custom badge files and duplicate imports stay untouched.

## 1.0.3 - 2026-12-16

Kelou now ships a Waybar badge with a water drop for focus, a cup for breaks
and a sunrise when time is up. Upgrading leaves your desktop unchanged.

- If you already use `custom/kelou`, run `kelou setup waybar` and reload
  Waybar. Kelou backs up your stylesheet and installs the theme and icons.
- Run `kelou setup waybar --restore` and reload Waybar to remove the badge
  without losing later edits to your stylesheet.

## 1.0.2 - 2026-12-16

Kelou uses less memory when scrolling through long notes and ships a smaller
Linux binary. Existing tasks, notes, timers, and settings need no migration.

- Notes now prepares only the lines visible on screen. Scrolling through a
  large collection of multiline notes takes less CPU time.
- The executable is about 16% smaller. The Unicode tables share repeated
  blocks while keeping the same character widths and grapheme boundaries.

## 1.0.1 - 2026-12-16

Kelou protects changes made in another window and keeps the countdown accurate
when the database is busy. Your existing database needs no migration.

- If another window renames or completes a task while you are confirming
  deletion, Kelou keeps the task and its notes.
- Settings preserves changes to fields you left alone. If two windows choose
  different values for the same field, Kelou cancels the save and asks you
  to reopen Settings.
- `kelou status` and `kelou status --waybar` now include time spent waiting
  for the database when calculating the time left.

## 1.0.0 - 2026-12-12

Kelou 1.0 keeps your existing tasks, notes, timer, and settings. This release
fixes problems when two windows are open and reduces the size of the binary.

- The cursor stays on the selected note when another window removes an earlier
  note. If the selected note changes or disappears, Kelou cancels the delete
  prompt. A failed refresh also cancels pending task and note deletions.
- Each press of `m` toggles the saved motion setting, even when two windows
  change it in quick succession.
- Adding the first task after a break ends leaves the timer at “Break over”.
- Kelou reports an invalid saved interval instead of crashing while drawing it.
- The heron uses less space in the executable. Kelou skips redraws of static
  screens and avoids rebuilding unchanged Waybar output on every poll.

## 0.2.4 - 2026-12-07

Fix Settings input doubling on failed saves and add a one-line Linux installer
and demo to the README.

- The Settings form no longer doubles the Focus and Break fields when a save
  fails on an out-of-range duration or a database error.
- Added a demo and a one-line installer for any x86_64 Linux distribution with
  glibc 2.35 or newer (`curl -fsSL https://kelou.org/install.sh | sh`) to the
  README.

## 0.2.3 - 2026-12-07

Add the heron stage, a drop progress bar with end times, inline footer hints,
and fixes for Greek title matching and quoted editors.

- A heron and its water bowl now sit below the timer card in the full layout: it
  bends to drink during focus, shifts onto one leg during a break, sleeps when
  paused or idle, and looks up when time is up. Pressing `m` stops its
  animation.
- The full-layout progress bar now draws one drop per minute in groups of five
  (scaling to coarser steps for long intervals or narrower terminals), with the
  current minute pulsing while running. It replaces the `of 25m` label.
- Running intervals now show their local end time in the card title (for example
  `Focus · until 14:30`).
- `q quit`, `Esc/q back`, and `Ctrl-C quit` now sit inline with the other footer
  keys instead of pinned to the right, reversing the 0.2.2 right-alignment
  change.
- Accented Greek capital letters (`Ά`, `Έ`, `Ϊ`, and the rest) now match their
  lowercase forms when checking for duplicate unfinished task titles.
- `$VISUAL` and `$EDITOR` commands with quotes (such as `emacsclient -a ""`) now
  work when editing notes.
- In the compact layout, the `Done today` heading is now bold with a dim count,
  matching `Todo`.

## 0.2.2 - 2026-12-07

Remove the `?` key list overlay and clean up unused code.

- Removed the `?` key list overlay because every active key now shows in the
  footer; pressing `?` does nothing on the main screen, in Notes, or in
  History.
- Footers now show `q quit` on the right on the main screen and `Esc/q back`
  on the right in Notes and History.
- Removed unused internal code across the codebase with no change in behaviour.

## 0.2.1 - 2026-12-06

Show every key in the footer and make `?` work in every view.

- The main footer now shows every applicable key across two rows at 80×24 and
  wraps onto extra rows on narrower terminals instead of hiding lower-priority
  keys.
- Footer timer hints match what each key does in each state: `b break` is
  omitted while a focus interval is running, `p` appears wherever it pauses or
  resumes, and `s stop` appears when an interval has expired.
- Pressing `?` now works in Notes and History as well as the main screen,
  listing the current view's keys and switching to multiple columns or short
  labels on small terminals so no row gets cut off.
- Opening New task, Edit title, Settings, or a delete confirmation replaces the
  footer with that mode's own keys instead of showing main-screen keys or a
  clipped inline hint.
- Notes and History footers now show `? keys` and `Esc/q back`.

## 0.2.0 - 2026-12-06

Redesigned TUI with a centred timer card, seasonal motion, a Settings form, and
updated Notes and History views.

- The main screen now centres up to 84 columns around a rounded timer card with
  large countdown digits and a bottom progress bar. Terminals smaller than 60×20
  keep the compact layout.
- Footer key hints show the keys that apply to the current timer state and drop
  lower-priority hints on narrow terminals instead of cutting words. Press `?`
  to open a list of every key.
- Pressing `t` now opens Settings with Focus minutes, Break minutes, and Seasons
  (`Northern` or `Southern`).
- The timer card animates snow, petals, fireflies, or falling leaves for the
  current season. Press `m` to turn motion on or off (remembered across
  restarts). Motion pauses with the timer and stops when the terminal loses
  focus.
- Notes and History now open with breadcrumb headers aligned with the main
  screen (`kelou › <task> › Notes` with the note count, and `kelou › History`).
  Notes show right-aligned timestamps (`today 14:02`, `yesterday 09:10`, or a
  date), and History groups yesterday's completions under `Yesterday` with `✓`
  on each row.
- Task titles and note lines that do not fit the available width now end with
  `…`.
- Opening `kelou` upgrades the database automatically. An older `kelou`
  (including a bar watcher still running the previous binary) reports that it is
  older than the database until restarted; restart your bar after upgrading.

## 0.1.2 - 2026-12-04

Safer note viewing, clearer startup errors, and Unicode case-insensitive
duplicate detection.

- Opening a note in the editor and closing it without changes no longer marks it
  as edited or moves it ahead of newer notes.
- When Kelou cannot start (for example on a damaged database or one from a newer
  version of Kelou), it prints a readable explanation and exits `1` instead of a
  raw error name.
- Switching tasks, marking a task done, deleting it, or reopening from History
  now refuses to act if another window changed or deleted the task, shows a
  message, and reloads the list. Marking a task done twice no longer overwrites
  its completion time.
- Duplicate unfinished titles are refused case-insensitively for accented Latin,
  Greek, and Cyrillic letters too (for example `Écrire` and `écrire`); accents
  still count.
- Temporary note files now use random names, and the stripped release binary is
  about 28 KB smaller.

## 0.1.1 - 2026-12-03

Omarchy Shell support: the bar shows your latest note on hover.

- `kelou status --waybar` now prints a single Waybar JSON line (with the latest
  note in the tooltip) and exits, printing nothing when idle, so polling bars
  like Omarchy Shell can show hover tooltips.
- Updated the README with Omarchy Shell (Omarchy 4.5+) setup instructions,
  replacing the older Omarchy Waybar example.

## 0.1.0 - 2026-11-30

First Linux release: install Kelou from the AUR, a prebuilt binary, or Nix.

- Prebuilt x86_64 Linux binary tarball and `.sha256` checksum on each GitHub
  release (requires system SQLite and glibc 2.35 or newer).
- Arch Linux package `kelou-bin` on the AUR (`yay -S kelou-bin`).
- Nix flake for `x86_64-linux` and `aarch64-linux` (`nix run github:nuggocto/kelou`
  or `nix profile install github:nuggocto/kelou`).
- `kelou` now builds as a position-independent executable (PIE).
- Updated README with install, uninstall, and native plus Omarchy Waybar
  instructions.

## 0.0.25 - 2026-11-29

Colour: the TUI now follows your terminal theme, with a progress bar for the
running interval.

- Add terminal-theme colours to the TUI using the 16-colour ANSI palette for
  timer state, the selected row, Done today titles, and footer messages, plus
  italic styling for the daily quote. Respects `NO_COLOR`.
- Show a progress bar under Current while a focus or break interval is running
  or paused.
- Document Waybar CSS state styling in the README.

## 0.0.24 - 2026-11-29

Fixes from testing on a real machine: notes work without `$EDITOR`, the bar
focuses an open Kelou window on Hyprland 0.57, and duplicate tasks are refused.

- Notes now fall back to the first of `nvim`, `vim`, `vi`, or `nano` on `$PATH`
  when `$VISUAL` and `$EDITOR` are unset, and show "No editor found; set
  $EDITOR" if none is installed.
- `kelou open` now uses Hyprland 0.57's Lua dispatch syntax to focus an open
  Kelou window.
- Adding or renaming a task now refuses titles that already match an unfinished
  task (ignoring case), showing "Already in your list" while keeping the form
  open.

## 0.0.23 - 2026-11-29

Fixes from a fourth review: notes and renames stay safe with two windows open,
and long notes scroll.

- An open notes view now returns to the main screen with "That task no longer
  exists" if another window replaces its task.
- Saving a task rename after another window already renamed it is now refused
  instead of overwriting the newer title.
- Long notes taller than the screen now scroll line by line with `j`/`k` and
  the arrow keys before moving to the next or previous note.

## 0.0.22 - 2026-11-29

Fixes from a third review: safer shutdown, notes cannot land on a replaced
task, visible tabs, and honest list notices.

- Closing the terminal while Kelou shuts down no longer leaves it in a broken
  state.
- A note saved after another window replaced its task is refused instead of
  landing on the wrong task.
- Tabs in notes now show as spaces, so indentation stays visible without
  changing the saved text.
- Todo, Done today, History, and Notes show a "Showing ..." notice only when
  rows are actually hidden.
- Picking a task another window just finished now says "That task is already
  done", and output errors from `kelou --version` and `kelou status` print a
  `kelou:` message.

## 0.0.21 - 2026-11-29

Fixes from a review: safer edits with two windows open, a private data folder,
and more reliable reloads and resizing.

- Safer edits across two open windows: task renames/deletes and note
  edits/deletes check row timestamps so reused IDs or concurrent edits are
  refused (keeping edited note text in its temp file), adding a task (`a`) is
  atomic, and writes recheck the database schema version after locking.
- Create Kelou's data directory with mode `0700` and tighten existing group or
  other permissions on TUI start.
- Show the latest 100 notes (oldest first) in the notes view, with a notice
  when older notes exist.
- Reopen and reload automatically in the TUI when `kelou.db` is replaced or
  removed on disk, and keep edited note text in its temp file if replaced while
  the editor is open.
- Keep terminal resize working after returning from the external note editor on
  terminals with in-band resize (such as Ghostty).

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
