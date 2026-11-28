# Kelou (刻漏)

A local Pomodoro timer. Pick one task in the terminal, jot down where
to start, then leave the terminal behind. Waybar shows the task and the time
remaining on whichever workspace you're using.

## Try it

### Requirements

- Linux
- [mise](https://mise.jdx.dev/) (installs the pinned Zig 0.17.1 toolchain), or
  Arch's `zig` package while `zig version` prints `0.17.1`
- System SQLite (`pacman -S sqlite` on Arch Linux)

### Build and install

With mise:

```sh
mise install
mise run fetch
mise run release
install -Dm755 zig-out/bin/kelou ~/.local/bin/kelou
install -Dm755 contrib/kelou-open ~/.local/bin/kelou-open
```

On Arch without mise (while `zig version` prints `0.17.1`):

```sh
sudo pacman -S zig sqlite
zig build -Doptimize=safe
install -Dm755 zig-out/bin/kelou ~/.local/bin/kelou
install -Dm755 contrib/kelou-open ~/.local/bin/kelou-open
```

Make sure `~/.local/bin` is on your `PATH`.

### First run

Open the TUI:

```sh
kelou
```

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
