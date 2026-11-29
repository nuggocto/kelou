# Kelou (刻漏)

[![CI](https://github.com/nuggocto/kelou/actions/workflows/ci.yml/badge.svg?branch=shrek)](https://github.com/nuggocto/kelou/actions/workflows/ci.yml)

A local Pomodoro timer. Pick a task in the terminal, note where to start, and
close the window. Waybar shows the task and time left on every workspace.

## Try it

```sh
# Arch (system Zig 0.17.1)
sudo pacman -S zig sqlite
git clone https://github.com/nuggocto/kelou.git && cd kelou
zig build -Doptimize=safe --prefix ~/.local
kelou
```

```sh
# With mise (pins Zig 0.17.1; still needs system SQLite)
git clone https://github.com/nuggocto/kelou.git && cd kelou
mise install && mise run install
kelou
```

- `~/.local/bin` must be on `PATH`.
- The first build downloads its Zig dependencies.
- To update, run `git pull` and repeat the install command.
- To uninstall, remove `~/.local/bin/kelou` (and the database below for a clean
  slate).

### Keys

Letters work in either case. Titles keep the case you type.

| Key | Action |
| --- | --- |
| `j` / `k`, `Up` / `Down` | Move between Current and Todo |
| `Enter` | Make the selected Todo task Current (or reopen from History) |
| `a` | Add a task to Todo (becomes Current if none is set) |
| `e` | Rename the selected task |
| `d` | Mark the selected task done |
| `x` | Delete the selected task (asks `y/n`; only `y` deletes) |
| `n` | Open notes for the selected task (`a` add, `e` edit, `x` delete, `Esc`/`q` back) |
| `h` | Open History (`j`/`k` move, `Enter` reopen into Todo, `Esc`/`q` back) |
| `Space` | Start focus when idle, expired, or on a break; pause or resume focus |
| `p` | Pause or resume the active interval (focus or break) |
| `b` | Start a break |
| `s` | Stop the timer |
| `t` | Edit focus and break durations in minutes (`Tab` switches fields) |
| `q`, `Ctrl-C` | Quit |

Notes open in `$VISUAL`, then `$EDITOR`, then the first of `nvim`, `vim`, `vi`,
or `nano` on `$PATH`. Close the TUI anytime. A running timer keeps counting down
across suspend and reboot. Kelou uses your terminal's colours and honours
`NO_COLOR`.

### Waybar

Add `"custom/kelou"` next to `"clock"` in `modules-center`:

```jsonc
"modules-center": ["clock", "custom/kelou"],
```

Define the module in your Waybar config:

```jsonc
"custom/kelou": {
  "exec": "kelou status --waybar --watch",
  "return-type": "json",
  "escape": true,
  "max-length": 48,
  "restart-interval": 5,
  "on-click": "kelou open",
  "on-click-right": "kelou toggle"
}
```

`kelou open` focuses an existing `Kelou` window on Hyprland. Otherwise it runs
`kelou` with `xdg-terminal-exec`, or falls back to `$TERMINAL -e`.

Waybar needs `kelou` on its `PATH`. If Waybar runs as a systemd user service
(such as under `uwsm`), `~/.local/bin` may not be on `PATH`; use
`/home/<user>/.local/bin/kelou` in `exec`, `on-click`, and `on-click-right`.

On Omarchy, set `"on-click": "omarchy-launch-or-focus-tui kelou"` instead.

Restart Waybar after saving the config (`killall waybar && waybar &`, or your
session's reload command).

Kelou sets CSS classes on the Waybar module (`focus`, `break`, `running`,
`paused`, `expired`, `idle`). Example rules for `style.css` (on Omarchy, you
can swap the hex values for your theme's colour variables):

```css
#custom-kelou.focus.running { color: #e06c75; }
#custom-kelou.break.running { color: #98c379; }
#custom-kelou.paused        { color: #e5c07b; }
#custom-kelou.expired       { color: #c678dd; font-weight: bold; }
```

### Other bars and scripts

- `kelou status` prints the timer and task once, or nothing when idle.
- `kelou toggle` pauses or resumes the active interval, and does nothing when
  idle or expired.

### Daily quote

Put one quote per line in `$XDG_CONFIG_HOME/kelou/quotes.txt` (default
`~/.config/kelou/quotes.txt`). Kelou ships no quotes of its own and never
creates or writes that file, so you can put any lines you like in it.

Kelou picks one usable line per day (valid UTF-8, up to 512 bytes; file up to
64 KiB) and advances at local midnight. Edits appear the next time you open
Kelou. Example:

```text
One thing at a time.
Start before you feel ready.
Finish the small thing first.
```

### Data

Kelou stores its database at `$XDG_DATA_HOME/kelou/kelou.db` (default
`~/.local/share/kelou/kelou.db`). It creates the file on first launch.
Upgrading from `0.0.1` updates the database automatically the first time you
open Kelou. Delete that file to reset Kelou.
