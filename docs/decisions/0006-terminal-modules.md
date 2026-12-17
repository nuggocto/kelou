# 0006 Split terminal state, layout and drawing

Accepted, 2026-12-17.

## Context

The terminal loop, SQLite refreshes, keyboard input and drawing shared one
file. Even a test that edited a title without opening a terminal had to
construct a palette. Notes scrolling needed the same row measurements as
drawing, but the measurements lived among the drawing functions.

## Decision

Keep one Zig application module rooted at `src/main.zig`. Group related files
under `src/` and use direct imports. The terminal has four responsibilities
with different lifetimes.

- `tui/run.zig` owns the terminal, helper thread and event loop. It supplies
  the clock and calendar, and restores terminal modes after the note editor.
- `tui/app.zig` owns the database connection, input state and loaded rows.
  Notes and History keep their own arenas and cursors across frames.
- `tui/view/` calculates layout, formats text and resolves selection. Input
  and drawing share the same calculations for visible note rows.
- `tui/draw/` owns frame memory, reusable rows, the palette and animation
  state. `tui/animation/` supplies the heron frames and particle simulation.

Both the TUI and the Waybar watcher use `storage/database_file.zig` to check
file identity. Each caller decides how to handle a missing database. Only
the TUI may create it.

## Consequences

The application tests can drive key presses and day changes with a fixed
clock and calendar. Drawing still updates scroll positions and the cursor
of the active input. Passing the app and renderer separately makes those
writes visible without copying the loaded lists.

libvaxis borrows text until the frame is flushed. The function that builds
the screen model must call `vx.render` while the model is alive. The renderer
resets the frame arena at the start of the next frame.
