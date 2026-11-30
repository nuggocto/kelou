# kelou-bin (AUR)

This folder mirrors the `kelou-bin` AUR repository (`PKGBUILD` and generated `.SRCINFO`).

On each release, once the GitHub release workflow has published the tarball and `.sha256`:

1. Set `pkgver` to the new version, reset `pkgrel=1`, and replace `sha256sums` with the hash from `kelou-<version>-x86_64-linux.tar.gz.sha256` (never push `SKIP`).
2. Generate metadata with `makepkg --printsrcinfo > .SRCINFO` and test locally with `makepkg -si`.
3. Push `PKGBUILD` and `.SRCINFO` to `ssh://aur@aur.archlinux.org/kelou-bin.git`.
4. Commit the updated `PKGBUILD` and `.SRCINFO` back to this repository.
