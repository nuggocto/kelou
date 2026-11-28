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
