# Kelou (刻漏)

A local Pomodoro timer. Pick one task in the terminal, jot down where
to start, then leave the terminal behind. Waybar shows the task and the time
remaining on whichever workspace you're using.

## Try it

### Requirements

- Linux
- [mise](https://mise.jdx.dev/) (installs the pinned Zig 0.17.1 toolchain)
- System SQLite (`pacman -S sqlite` on Arch Linux)

### Build and install

```sh
mise install
mise run fetch
mise run release
install -Dm755 zig-out/bin/kelou ~/.local/bin/kelou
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
  "on-click": "omarchy-launch-or-focus-tui kelou",
  "on-click-right": "kelou toggle"
}
```

If you aren't on Omarchy, replace `on-click` with your terminal launcher, such
as `foot -e kelou` or `ghostty -e kelou`.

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
