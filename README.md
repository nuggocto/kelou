# Kelou (刻漏)

[![CI](https://github.com/nuggocto/kelou/actions/workflows/ci.yml/badge.svg?branch=shrek)](https://github.com/nuggocto/kelou/actions/workflows/ci.yml)

A local Pomodoro timer. Pick a task in the terminal and press Space to start.
You can close the window and follow the countdown in Waybar or Omarchy Shell.

![Demo: adding tasks and a note, running a focus interval, quitting while kelou status keeps counting, then reopening and taking a break](docs/demo.gif)

## Install

### Any Linux distribution (x86_64)

```sh
curl -fsSL https://kelou.org/install.sh | sh
```

The script downloads the latest release, checks its SHA-256, and copies
`kelou` to `~/.local/bin`. It needs glibc 2.35 or newer and SQLite. To pick a
release or a directory, pass options after `sh -s --`, such as
`sh -s -- --version 0.2.3` or `sh -s -- --bin-dir "$HOME/bin"`.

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
VERSION=1.0.4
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

- `~/.local/bin` must be on `PATH` (for the install script, source, and tarball installs).
- The first build downloads its Zig dependencies.
- To update, run `git pull` and repeat the install command.

### Uninstall

If you enabled the Waybar badge, run `kelou setup waybar --restore` before
removing Kelou. Remove the `custom/kelou` module from Waybar and reload it.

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
| `x` | Delete the selected task (asks `y/n`) |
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

<img src="docs/waybar.png" width="540" alt="Waybar clock next to Kelou's water drop, countdown and task title">

Already have the `custom/kelou` module? Upgrade Kelou, run the command
below and reload Waybar to enable the badge.

```sh
kelou setup waybar
```

Kelou backs up your existing `style.css` in the `kelou` folder next to it,
installs the bundled icons and CSS, and adds one import. It leaves your
module order and click actions alone. Run `kelou setup waybar --restore`
and reload Waybar to remove the import. Later edits to your stylesheet stay
in place.

**Already copied the badge by hand?** Run `kelou setup waybar` to check it.
If the import and all six files match, Kelou offers `kelou setup waybar --adopt`.
This saves a backup and marks the import in place. The badge looks the same.
After adoption, `--restore` removes the import. Keep your manual setup if
you want to manage it yourself.

**First time using Waybar with Kelou?** Add `"custom/kelou"` to your preferred
module list. For example, place it next to the clock in `modules-center`:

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
default `PATH`. For install-script, source, and tarball installs, if Waybar runs
as a systemd user service (such as under `uwsm`), `~/.local/bin` may not be on
`PATH`; use `/home/<user>/.local/bin/kelou` in `exec`, `on-click`, and
`on-click-right`.

Setup expects a writable, regular `style.css` in `$XDG_CONFIG_HOME/waybar`
(default `~/.config/waybar`). If you manage your stylesheet with symlinks or
use another location, copy [examples/waybar](https://github.com/nuggocto/kelou/tree/shrek/examples/waybar)
into a `kelou` directory beside the stylesheet and add this import yourself:

```css
@import url("kelou/kelou.css");
```

Reload Waybar after saving. The drop marks focus, the cup marks a break,
and the sunrise means time is up. The badge disappears when idle.
For custom styles, see the [Waybar CSS classes](docs/book.md#waybar-watcher).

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
`~/.local/share/kelou/kelou.db`), created on first launch. Opening `kelou`
upgrades an older database automatically; if a bar watcher is still running an
older binary, restart the bar after upgrading. Delete that file to reset Kelou.
