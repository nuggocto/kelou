# 0004: Prebuilt release binary and `kelou-bin` on the AUR

Accepted, 2026-11-29.

## Context

Kelou needs a straightforward Linux installation path for Arch users (including
Omarchy) and anyone who wants a binary without installing Zig.

Zig is not backward compatible between releases. Arch's `zig` package tracks
upstream releases, so a source `PKGBUILD` with `makedepends=(zig)` breaks as
soon as Arch moves past 0.17.1. Avoiding that would mean downloading a pinned
Zig tarball plus the pinned libvaxis and `uucode` dependency tarballs inside
the `PKGBUILD` and maintaining two AUR packages (`kelou` and `kelou-bin`).

At the same time, Kelou already links system `libsqlite3` dynamically (see
`0001-hand-written-sqlite-bindings.md`) and has not vendored SQLite.

## Decision

Build and publish a single prebuilt x86_64 glibc binary on version tags from
GitHub Actions, and publish only `kelou-bin` to the AUR.

- A tag-triggered workflow (`.github/workflows/release.yml`) builds `kelou`
  with `-Doptimize=safe` (stripped) on Ubuntu 22.04 so it links an older glibc
  (2.35) and runs on current Arch, Ubuntu, and other Linux distributions.
- Each GitHub release attaches `kelou-<version>-x86_64-linux.tar.gz` (binary,
  `LICENSE`, `README.md`) and its `.sha256` checksum, using that version's
  `CHANGELOG.md` entry as release notes.
- On the AUR, ship only `kelou-bin` (declaring `provides=(kelou)` and
  `conflicts=(kelou)`), which installs the release binary after checking its
  sha256. Drop the source AUR package.
- Keep `sqlite` (`libsqlite3`) as a dynamic system dependency instead of
  vendoring SQLite.
- Users and packagers who want a reproducible source build use the Nix flake
  (which pins Zig 0.17.1 and fetches libvaxis and `uucode` offline) or build
  from the tagged source tarball with Zig 0.17.1.

## Consequences

- One release binary serves both `kelou-bin` on the AUR and manual tarball
  installs, and updating the AUR on release is just bumping `pkgver` and one
  sha256.
- Arch users are insulated from Arch's `zig` package moving past 0.17.1.
- The prebuilt binary covers x86_64 Linux only; ARM64 or other architectures
  must build from source or through Nix until another target is added.
- The binary requires system `sqlite` (`libsqlite3`) and glibc 2.35 or newer.
- Users of the tarball or `kelou-bin` trust the binary built by GitHub Actions
  rather than compiling locally from source.
