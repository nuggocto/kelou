# Agent instructions

## Skills

- Use the `zig` skill for project work.
- Use the `unslop` skill for all writing.
- Use the `tiger-style` skill when designing, implementing, refactoring,
  or reviewing code. Apply it within the requested scope and follow the
  project's language conventions. Do not use it to justify unrelated
  rewrites or speculative complexity.
- Use the `test-quality` skill when writing or reviewing tests.
- Use the `qa` skill when verifying user-visible behavior, packaged artifacts,
  supported platforms, or a release candidate.

## Project

- `PROJECT.md` is the specification. Its "Rules the implementation must
  preserve" are requirements, not suggestions. Read the relevant section
  before changing behavior.
- Change `PROJECT.md` only when the user agrees to change the plan.

## Branches, commits and PRs

- `shrek` is the permanent default and production branch. Never rename or replace it.
- If no PR is requested, work directly on `shrek`.
- `username` below means the contributor's GitHub username, such as `alice-donkey`.
- If a PR is requested, create a task branch from `username-donkey` (create it
  from `shrek` if it does not exist) and target `shrek`. Check that the PR includes no unrelated commits.
- Use `username-puss-in-boots` only when the user explicitly requests an experiment.
- Do not commit, push, open, or merge a PR unless requested.
- Never refer to work by its roadmap label in commit messages, PR titles or
  descriptions, or code comments. The roadmap in `PROJECT.md` labels phases
  with numbers and planned versions ("Phase 2", "the `0.0.2` work"). Those
  labels mean nothing to someone reading the history or the code. Describe
  the change or the missing behavior instead. Release versions are fine in
  release commits and the changelog.
- Use conventional commit messages and PR titles: `fix: summary` or `fix(scope): summary`. Valid types are `feat`, `fix`, `docs`, `chore`, `refactor`, and `test`. Use the affected package or area as the scope when helpful.

## General Principles

- If the repo uses `docs/book.md`, update it when a completed change alters
  behavior, architecture, setup, or operation. Explain significant changes and tradeoffs. Use `explaining-code` when useful and `show-me` when a diagram would help.
- Skip routine tool use, dead ends, and trivial edits in the write-up. Report
  failed checks that affect confidence in the result.
- Add a decision record for significant architectural decisions as
  `docs/decisions/NNNN-short-title.md`, numbered in order.
- Preserve user work and avoid unrelated edits.
- Prefer straightforward code and avoid premature abstractions.
- Extract functions when they clarify responsibility, isolate side effects,
  or remove meaningful duplication.
- Do not split code merely to reduce function length.
- Write comments that explain why the code does something non-obvious,
  especially when a constraint or workaround would be easy to miss.
  Don't repeat what the code already shows. Never mention roadmap labels in
  comments.
- Before adding complexity for a speculative or vanishingly unlikely race or security edge case, explain the concrete failure mode, likelihood, and complexity cost to the user and get their buy-in. Do not silently expand scope for theoretical robustness.
- Stop every server, app, and display you start before you finish. Never
  detach them (`setsid`, `nohup`, `disown`) so they outlive your session. If
  one stops while you work, including because the user stopped it, ask before
  starting it again. Use the `kick` CLI for processes that listen on ports,
  such as the `kelou-site` dev server. Kelou itself opens no ports.
- Never stop, restart, reconfigure or suspend anything on the user's desktop:
  their running Waybar, its config, or the machine itself. The manual
  verification steps in `PROJECT.md` are for the user to run. To test the
  watcher, run `kelou status --waybar --watch` in the foreground under
  `timeout`, with `XDG_DATA_HOME` and `XDG_CONFIG_HOME` pointing at a
  temporary directory.

## Testing

- Only add a test if its failure would tell you something is actually broken.
  Assertions on styling values, colors, or internal structure fail on harmless
  changes and pass on real bugs, so leave them out.
- Test actual implementation, do not duplicate logic into tests. Checking
  behavior against the transition table in `PROJECT.md`, or against an
  independent reference model, is not duplication.

## Deterministic Simulation Testing (DST)

- Prefer pure, deterministic core logic.
- Abstract all I/O, time, network, randomness, and scheduling behind interfaces.
- Make the real code runnable inside a seeded simulator.
- Design so any bug found with a seed can be perfectly replayed.
- In Kelou, the timer and task core takes `now` and local-time conversion as
  inputs and never reads the system clock. Tests set `TZ` and call `tzset`,
  because `localtime_r` reads the environment.

## Project workflow

These commands work once `build.zig` and `mise.toml` exist. A bare `zig`
runs Arch's system package, which can differ from the pinned version, so run
Zig through these mise tasks or `mise exec -- zig …`.

- Toolchain: `mise install` (Zig 0.17.1, pinned in `mise.toml`)
- Install dependencies: system SQLite (`pacman -S sqlite` on Arch), then
  `mise run fetch` for libvaxis and its dependencies
- Format: `mise run fmt` (must print nothing)
- Lint: no separate linter. `mise run build` must compile without errors.
- Run tests: `mise run test` (debug, then `safe`)
- Vulnerabilities: no scanner exists for Zig. When `build.zig.zon` changes,
  review the new dependency URLs and hashes.
- Build: `mise run build`
- Release build: `mise run release`
- Install locally: `mise run install`
- CI: GitHub Actions uses `mlugg/setup-zig` (which reads the Zig version from
  `build.zig.zon`) to run format, debug and safe tests, and the release build
  on every PR; a PR is only mergeable when CI is green. `mise` is for local
  work only, and `mise.toml` and `build.zig.zon` must name the same Zig
  version.

- Run the checks relevant to the change.
- Report which checks passed, failed, or were not run.
- Do not claim something works unless it was verified.
