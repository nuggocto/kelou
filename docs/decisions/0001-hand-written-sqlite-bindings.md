# 0001: Hand-written SQLite bindings

Accepted, 2026-11-28.

## Context

Kelou stores everything in system SQLite. Zig 0.17.1 removed `@cImport`, so
generated bindings now come from the official `translate-c` package, fetched
as a build dependency.

Kelou needs about 15 SQLite functions: open, close, prepare, step, reset,
finalize, a few binds and column reads, `exec`, `errmsg` and
`busy_timeout`.

## Decision

Write the `extern fn` declarations by hand in the SQLite adapter module and
link the system `libsqlite3`. Define the few constants Kelou uses
(`SQLITE_OK`, `SQLITE_ROW`, `SQLITE_DONE`, `SQLITE_BUSY`, the open flags and
`SQLITE_TRANSIENT`) in the same module.

## Consequences

- One fewer fetched dependency for the offline Arch and Nix builds, and no
  translate step in `build.zig`.
- No generated code to review. The declarations are short enough to check
  against `sqlite3.h` by eye.
- Kelou maintains the declarations itself. A mismatched signature is an ABI
  bug that the compiler can't catch, so the adapter's integration tests must
  call every declared function at least once.
- Adding a SQLite function means adding its declaration by hand.
