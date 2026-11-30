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
      forAllSystems = nixpkgs.lib.genAttrs systems;
      version = builtins.head (
        builtins.match ''.*\.version[[:space:]]*=[[:space:]]*"([^"]+)".*'' (
          builtins.readFile ./build.zig.zon
        )
      );
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          deps = pkgs.callPackage ./nix/deps.nix { };
        in
        {
          default = pkgs.stdenv.mkDerivation {
            pname = "kelou";
            inherit version;
            src = ./.;

            nativeBuildInputs = [
              pkgs.zig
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

      apps = forAllSystems (system: {
        default = {
          type = "app";
          program = "${self.packages.${system}.default}/bin/kelou";
          meta.description = "Local Pomodoro timer for the terminal with a Waybar module";
        };
      });

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.zig
              pkgs.sqlite
              pkgs.pkg-config
            ];
          };
        }
      );
    };
}
