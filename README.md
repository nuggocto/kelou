# Kelou (刻漏)

[![CI](https://github.com/nuggocto/kelou/actions/workflows/ci.yml/badge.svg?branch=shrek)](https://github.com/nuggocto/kelou/actions/workflows/ci.yml)

A local Pomodoro timer. Pick a task in the terminal, note where to start, and
close the window. Waybar shows the task and time left on every workspace.

![Demo: adding tasks and a note, running a focus interval, quitting while kelou status keeps counting, then reopening and taking a break](docs/demo.gif)

## Install

### Any Linux distribution (x86_64)

```sh
curl -fsSL https://kelou.org/install.sh | sh
```

The script downloads the latest release, checks its SHA-256, and copies
`kelou` to `~/.local/bin`. It needs glibc 2.35 or newer and SQLite. To pick a
release or a directory, pass options after `sh -s --`, such as
`sh -s -- --version 0.2.2` or `sh -s -- --bin-dir "$HOME/bin"`.

### Arch (AUR)

```sh
yay -S kelou-bin   # or: paru -S kelou-bin
```

Or without an AUR helper:

```sh
git clone https://aur.archlinux.org/kelou-bin.git && cd kelou-bin && makepkg -si
```

Installs `/usr/bin/kelou` and pulls in `sqlite`.

### Release binary (x86_64 Linux)

Needs system SQLite (`libsqlite3`) and glibc 2.35 or newer.

```sh
VERSION=0.2.3
URL="https://github.com/nuggocto/kelou/releases/download/v${VERSION}/kelou-${VERSION}-x86_64-linux.tar.gz"
curl -fsSLO "$URL"
curl -fsSLO "${URL}.sha256"
sha256sum -c "kelou-${VERSION}-x86_64-linux.tar.gz.sha256"
tar -xzf "kelou-${VERSION}-x86_64-linux.tar.gz"
install -Dm755 "kelou-${VERSION}-x86_64-linux/kelou" ~/.local/bin/kelou
```

### Nix

With flakes enabled:

```sh
nix run github:nuggocto/kelou             # try it
nix profile install github:nuggocto/kelou # install it
```

### From source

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

- `~/.local/bin` must be on `PATH` (for source and tarball installs).
- The first build downloads its Zig dependencies.
- To update, run `git pull` and repeat the install command.

### Uninstall

- AUR: `yay -R kelou-bin` (or `sudo pacman -R kelou-bin`)
- Nix: `nix profile remove kelou`
- Install script, source or release binary: remove `~/.local/bin/kelou`

Delete the database below for a clean slate.

## Usage

### Keys

Letters work in either case. Titles keep the case you type.

| Key | Action |
| --- | --- |
| `j` / `k`, `Up` / `Down` | Move between Current and Todo |
| `Enter` | Make the selected Todo task Current (or reopen from History) |
| `a` | Add a task to Todo (becomes Current if none is set) |
| `e` | Rename the selected task |
| `d` | Mark the selected task done |
| `x` | Delete the selected task (asks `y/n`; `y` or `Y` deletes) |
| `n` | Open notes for the selected task (`a` add, `e` edit, `x` delete, `Esc`/`q` back) |
| `h` | Open History (`j`/`k` move, `Enter` reopen into Todo, `Esc`/`q` back) |
| `Space` | Start focus when idle, expired, or on a break; pause or resume focus |
| `p` | Pause or resume the active interval (focus or break) |
| `b` | Start a break |
| `s` | Stop the timer |
| `t` | Open Settings: Focus and Break minutes, plus Seasons (`Northern` or `Southern`; `Tab`/`Up`/`Down` move, `Left`/`Right`/`Space` switch Seasons, `Enter` saves, `Esc` cancels) |
| `m` | Turn motion on or off: seasonal particles, heron animation, and drop pulse (remembered across restarts) |
| `q`, `Ctrl-C` | Quit |

The timer card shows snow, petals, fireflies, or leaves for the current season
(Northern by default; switch to Southern in Settings), and a heron beside a
water bowl sits below the card. Particles freeze while the timer is paused, and
all animation stops when the terminal loses focus or motion is off (`m`).

Notes open in `$VISUAL`, then `$EDITOR`, then the first of `nvim`, `vim`, `vi`,
or `nano` on `$PATH`. Close the TUI anytime. A running timer keeps counting down
across suspend and reboot. Kelou uses your terminal's colours and honours
`NO_COLOR`.

### Bar

#### Waybar (Hyprland)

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

Waybar needs `kelou` on its `PATH`. AUR and Nix installs put `kelou` on the
default `PATH`. For source and tarball installs, if Waybar runs as a systemd
user service (such as under `uwsm`), `~/.local/bin` may not be on `PATH`; use
`/home/<user>/.local/bin/kelou` in `exec`, `on-click`, and `on-click-right`.

Restart Waybar after saving the config (`killall waybar && waybar &`, or your
session's reload command).

Kelou sets CSS classes on the Waybar module (`focus`, `break`, `running`,
`paused`, `expired`, `idle`). Example rules for `style.css`:

```css
#custom-kelou.focus.running { color: #e06c75; }
#custom-kelou.break.running { color: #98c379; }
#custom-kelou.paused        { color: #e5c07b; }
#custom-kelou.expired       { color: #c678dd; font-weight: bold; }
```

#### Omarchy Shell (Omarchy 4.5+)

Add this entry to `bar.layout.center` after `omarchy.clock` in
`~/.config/omarchy/shell.json`. Omarchy Shell applies changes on save. The
module stays empty when no timer is running.

```json
{
  "id": "kelou",
  "type": "command",
  "exec": "kelou status --waybar",
  "interval": 1,
  "onClick": "kelou open",
  "onRightClick": "kelou toggle"
}
```

Omarchy Shell shows the time and task, with the latest note on hover; the state
colours are Waybar-only.

### Other bars and scripts

- `kelou status` prints the timer and task once, or nothing when idle.
- `kelou status --waybar` prints one Waybar JSON line with the note tooltip, or
  nothing when idle.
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
`~/.local/share/kelou/kelou.db`). It creates the file on first launch. Opening
`kelou` upgrades an older database automatically. Because `0.2.0` upgrades the
database, an older `kelou` (including a bar watcher still running the old
binary) reports that it is older than the database until it is restarted;
restart your bar after upgrading. Delete that file to reset Kelou.
