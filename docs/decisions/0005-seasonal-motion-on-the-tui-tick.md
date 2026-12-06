# 0005: Seasonal motion on the TUI tick and settings in SQLite

Accepted, 2026-12-06.

## Context

The redesigned TUI draws seasonal particles inside the empty area of the timer
card and adds two user preferences: whether motion is enabled and whether
seasons follow the Northern or Southern calendar.

Three design questions follow:

1. How to drive particle movement without adding another timer thread or waking
   the process at 30–60 fps.
2. How to keep particle state bounded and testable under deterministic
   simulation.
3. Where to store `motion_enabled` and `southern_seasons`: in a new config file
   under `$XDG_CONFIG_HOME/kelou`, or in `kelou.db` alongside `focus_minutes`
   and `rest_minutes`.

## Decision

- Step particles on the existing 250 ms TUI tick (see
  `0003-poll-instead-of-inotify.md`). Add no extra timer or thread. Pause
  updates while `Paused` and while the terminal reports lost focus via libvaxis
  `focus_out`/`focus_in`.
- Keep particles in a fixed-size array of at most 48 entries with no heap
  allocation per tick. Pass a seeded PRNG into the particle stepper so tests
  can replay any sequence of frames.
- Store `motion_enabled` (`0` or `1`, default `1`) and `southern_seasons`
  (`0` or `1`, default `0`) as checked columns on `state` in `kelou.db`,
  bumping `PRAGMA user_version` to 3. The TUI migrates 2 → 3 (and 1 → 2 → 3) in
  one transaction on startup.

## Consequences

- Motion adds no extra wake-ups, no background thread, and no per-tick
  allocations. Four frames per second fits slow snow, petals, fireflies, and
  falling leaves and keeps CPU use low.
- Particle logic stays pure and deterministic under a fixed seed.
- All Kelou-written state remains in one SQLite file (`kelou.db`), and
  `quotes.txt` stays the only user-edited file in `$XDG_CONFIG_HOME/kelou`. No
  config-file parser or atomic config writer is needed.
- Because `PRAGMA user_version` increases to 3, a Waybar watcher left running
  an older `kelou` binary reports the out-of-date message as soon as the TUI
  migrates the database, and recovers once Waybar restarts.
