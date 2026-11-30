{
  description = "Local Pomodoro timer for the terminal with a Waybar module";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAllSystems =
        f:
        nixpkgs.lib.genAttrs systems (
          system:
          let
            pkgs = nixpkgs.legacyPackages.${system};
            zig = pkgs.zig_0_17;
          in
          f { inherit system pkgs zig; }
        );
      version = builtins.head (
        builtins.match ''.*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*'' (
          builtins.readFile ./build.zig.zon
        )
      );
    in
    {
      packages = forAllSystems (
        { pkgs, zig, ... }:
        let
          deps = pkgs.callPackage ./nix/deps.nix { };
        in
        {
          default = pkgs.stdenv.mkDerivation {
            pname = "kelou";
            inherit version;
            src = ./.;

            nativeBuildInputs = [
              zig
              pkgs.pkg-config
            ];
            buildInputs = [ pkgs.sqlite ];

            dontConfigure = true;
            dontBuild = true;

            installPhase = ''
              runHook preInstall
              export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
              # Dereference linkFarm symlinks so Zig's relative paths from --system
              # stay valid when running build-time code generators (uucode).
              cp -rL "${deps}" "$TMPDIR/zig-deps"
              zig build \
                -Doptimize=safe \
                -Dcpu=baseline \
                --prefix "$out" \
                --system "$TMPDIR/zig-deps"
              runHook postInstall
            '';

            meta = {
              description = "Local Pomodoro timer for the terminal with a Waybar module";
              homepage = "https://github.com/nuggocto/kelou";
              license = pkgs.lib.licenses.asl20;
              mainProgram = "kelou";
              platforms = pkgs.lib.platforms.linux;
            };
          };
        }
      );

      apps = forAllSystems (
        { system, ... }:
        {
          default = {
            type = "app";
            program = "${self.packages.${system}.default}/bin/kelou";
            meta.description = "Local Pomodoro timer for the terminal with a Waybar module";
          };
        }
      );

      devShells = forAllSystems (
        { pkgs, zig, ... }:
        {
          default = pkgs.mkShell {
            packages = [
              zig
              pkgs.sqlite
              pkgs.pkg-config
            ];
          };
        }
      );
    };
}
