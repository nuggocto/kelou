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
