# Kelou (刻漏)

[![CI](https://github.com/nuggocto/kelou/actions/workflows/ci.yml/badge.svg?branch=shrek)](https://github.com/nuggocto/kelou/actions/workflows/ci.yml)

A local Pomodoro timer. Pick one task in the terminal, jot down where
to start, then leave the terminal behind. Waybar shows the task and the time
remaining on whichever workspace you're using.

## Try it

```sh
sudo pacman -S zig sqlite          # Arch: zig must be 0.17.1 (zig version)
git clone https://github.com/nuggocto/kelou.git && cd kelou
zig build -Doptimize=safe --prefix ~/.local
kelou
```

With [mise](https://mise.jdx.dev/) (installs the pinned Zig 0.17.1 toolchain;
still needs system SQLite): run `mise install && mise run install`.

This installs both `kelou` and `kelou-open` into `~/.local/bin`, which must be
on your `PATH`. The first build downloads its Zig dependencies (internet needed
once).

To update later, run `git pull` and repeat the same build command. To
uninstall, remove `~/.local/bin/kelou` and `~/.local/bin/kelou-open` (and the
database below if you want a clean slate).

### Keys

Keys in `0.0.1` (letters work in either case; typing a title keeps the case you
type):

| Key | Action |
| --- | --- |
| `a` | Add a task and make it Current |
| `e` | Rename the Current task |
| `x` | Delete the Current task |
| `Space` | Start focus when idle, expired, or on a break; pause or resume focus |
| `p` | Pause or resume the active interval (focus or break) |
| `b` | Start a break |
| `s` | Stop the timer |
| `t` | Edit focus and break durations in minutes (`Tab` switches fields) |
| `q`, `Ctrl-C` | Quit |

Close the TUI whenever you like. The running timer keeps counting down,
including across suspend and reboot.

### Waybar

List `"custom/kelou"` next to `"clock"` in `modules-center`, for example:

```jsonc
"modules-center": ["clock", "custom/kelou"],
```

Then define the module in your Waybar config:

```jsonc
"custom/kelou": {
  "exec": "kelou status --waybar --watch",
  "return-type": "json",
  "escape": true,
  "max-length": 48,
  "restart-interval": 5,
  "on-click": "kelou-open",
  "on-click-right": "kelou toggle"
}
```

`kelou-open` focuses an existing `Kelou` window on Hyprland, or opens `kelou`
through `xdg-terminal-exec` (falling back to `$TERMINAL -e kelou`).

Waybar must be able to find `kelou` and `kelou-open` on its `PATH`. When Waybar
runs as a systemd user service (for example under `uwsm`), `~/.local/bin` may
be missing from its `PATH`, so use full paths such as
`/home/<user>/.local/bin/kelou` in `exec`, `on-click`, and `on-click-right`.

On Omarchy, you can set `"on-click": "omarchy-launch-or-focus-tui kelou"`
instead.

Restart Waybar after editing the config (`killall waybar && waybar &`, or
through your session's reload command) so the new module appears.

### Other bars and scripts

- `kelou status` prints the current timer and task once (or nothing when idle).
- `kelou toggle` pauses or resumes the active interval and does nothing when
  idle or expired.

### Data

Kelou stores its database at `$XDG_DATA_HOME/kelou/kelou.db` (default
`~/.local/share/kelou/kelou.db`), created the first time you open `kelou`.
Deleting that file resets Kelou.
