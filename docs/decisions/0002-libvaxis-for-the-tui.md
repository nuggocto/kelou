# 0002: libvaxis for the TUI

Accepted, 2026-11-28.

## Context

The TUI needs raw mode, key input, resize handling, UTF-8 width, single-line
text editing for task titles, and a terminal restored on exit, on SIGHUP when
Omarchy closes the window, and on SIGTERM. Notes span several lines, so they
open in `$VISUAL` or `$EDITOR`, and the TUI has to give the terminal back to
the editor and take it over again afterwards.

The other option was a hand-rolled terminal layer on termios and ANSI escape
codes. It has no dependencies, but Kelou would own every terminal quirk.

## Decision

Use libvaxis. Its tagged releases (latest `v0.5.1`) target Zig 0.13. Its
`main` branch declares `minimum_zig_version = "0.17.0"` (checked
2026-11-28). Pin a `main` commit by hash with `zig fetch --save`.

## Consequences

- Kelou gets input parsing, widths, a text-input widget and screen handling
  without writing them.
- Two fetched dependencies, libvaxis and its lazy `uucode` dependency. Both
  must be prefetched at pinned hashes for the offline `PKGBUILD` and flake
  builds.
- Kelou depends on an untagged commit. Before moving the pin, build and run
  the TUI against the new commit and review the `build.zig.zon` diff.
- A Zig upgrade waits until libvaxis `main` supports the new version.
