{
  description = "cutl1ne, a native video editor built on ChezUI";
  inputs = {
    # The same nixpkgs as ChezUI, so both build with Zig 0.17.0.
    nixpkgs.url = "github:nixos/nixpkgs/31ecbaca1bdefa45dffc409f0250bd8039ea0010";
    # Packaged builds use this ChezUI revision; development commands use the sibling ../chezui checkout.
    chezui = {
      url = "git+ssh://git@github.com/hackrlabsinc/chezui";
      flake = false;
    };
  };
  outputs =
    { nixpkgs, chezui, ... }:
    let
      each =
        f:
        nixpkgs.lib.genAttrs [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (
          system: f nixpkgs.legacyPackages.${system}
        );
      config =
        pkgs:
        let
          inherit (pkgs) lib zig nixfmt;
          flags = "-Dsdl-include=${pkgs.sdl3.dev}/include -Dsdl-lib=${lib.getLib pkgs.sdl3}/lib -Dttf-prefix=${pkgs.sdl3-ttf}";
          inherit (pkgs.stdenv.hostPlatform) isLinux;
          # AT-SPI publishes the accessibility tree on Linux; other platforms don't have a bridge yet.
          accessibility = lib.optionals isLinux [
            pkgs.at-spi2-core
            pkgs.glib
          ];
          media = pkgs.ffmpeg-headless;
          # The Luau release in build.zig.zon, placed where Zig looks for fetched packages.
          luau = pkgs.fetchzip {
            url = "https://github.com/luau-lang/luau/archive/refs/tags/0.738.tar.gz";
            sha256 = "13dq891sjjq8pczi4fgkc7hldmvbp3bxjwnvc0n4ws7037bv5c4p";
          };
          luauPackage = "N-V-__8AAPjfGgFG_Ps7mXvCH5VHQbc2TojbrtiKBntwm277";
          # The nanosvg commit in build.zig.zon, which draws SVG pictures.
          nanosvg = pkgs.fetchzip {
            url = "https://github.com/memononen/nanosvg/archive/239e102ec2c691f2902e20ace2ed36ee4a35cfe6.tar.gz";
            sha256 = "18nl3y2f9g3jsrf32hgv3h0h8j7vv9dr27jibj9dbpq031x1rkam";
          };
          nanosvgPackage = "N-V-__8AAE5yBwD_bLZNt1HvBZCk6poKiYnxBFzEuwomFCsa";
          root = ''
            export PKG_CONFIG_PATH="${
              lib.makeSearchPath "lib/pkgconfig" (
                map lib.getDev (
                  accessibility
                  ++ [
                    media
                    pkgs.libffi
                    pkgs.pcre2
                  ]
                )
              )
            }''${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
            if [[ ! -f build.zig.zon || ! -f src/layout.zig ]]; then
              echo "Run this command from the cutl1ne repository root." >&2
              exit 2
            fi
            if [[ ! -f ../chezui/build.zig.zon ]]; then
              echo "Clone ChezUI next to cutl1ne, at ../chezui." >&2
              exit 2
            fi
          '';
          task = name: command: {
            type = "app";
            program = lib.getExe (
              pkgs.writeShellApplication {
                inherit name;
                runtimeInputs = [
                  zig
                  nixfmt
                  pkgs.pkg-config
                ];
                text = root + command;
              }
            );
          };
          verify = ''
            zig fmt --check build.zig build.zig.zon src
            nixfmt --check flake.nix
            zig build test ${flags}
            SDL_VIDEODRIVER=dummy zig build run ${flags} -- --smoke
          '';
          package = pkgs.stdenv.mkDerivation {
            pname = "cutl1ne";
            version = "0.1.0";
            src = lib.fileset.toSource {
              root = ./.;
              fileset = lib.fileset.unions [
                ./build.zig
                ./build.zig.zon
                ./src
                ./data
                ./README.md
                ./flake.nix
              ];
            };
            nativeBuildInputs = [
              zig
              nixfmt
              pkgs.pkg-config
            ];
            buildInputs = accessibility ++ [ media ];
            # build.zig.zon expects ChezUI beside the project.
            postUnpack = ''
              cp -r ${chezui} "$NIX_BUILD_TOP/chezui"
              chmod -R u+w "$NIX_BUILD_TOP/chezui"
              mkdir -p "$sourceRoot/zig-pkg"
              cp -r ${luau} "$sourceRoot/zig-pkg/${luauPackage}"
              cp -r ${nanosvg} "$sourceRoot/zig-pkg/${nanosvgPackage}"
              chmod -R u+w "$sourceRoot/zig-pkg"
            '';
            configurePhase = ''export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"'';
            buildPhase = "zig build ${flags} -Doptimize=ReleaseSafe --prefix $out";
            doCheck = true;
            checkPhase = verify;
            installPhase = ''
              test -x $out/bin/cutl1ne
            ''
            + lib.optionalString isLinux ''
              test -f $out/share/applications/cutl1ne.desktop
              test -f $out/share/mime/packages/cutl1ne-project.xml
            '';
            meta.mainProgram = "cutl1ne";
            meta.license = pkgs.lib.licenses.mit;
          };
        in
        {
          packages.default = package;
          checks.editor = package;
          formatter = nixfmt;
          apps = {
            default = {
              type = "app";
              program = lib.getExe package;
            };
            dev = task "dev" ''exec zig build run ${flags} -- "$@"'';
            build = task "build" ''exec zig build ${flags} "$@"'';
            test = task "test" ''exec zig build test ${flags} "$@"'';
            fmt = task "fmt" ''zig fmt build.zig build.zig.zon src && exec nixfmt flake.nix "$@"'';
            fmt-check = task "fmt-check" ''zig fmt --check build.zig build.zig.zon src && exec nixfmt --check flake.nix "$@"'';
            check = task "check" verify;
          }
          // lib.optionalAttrs isLinux {
            test-atspi = task "test-atspi" ''
              zig build ${flags}
              export PATH="${
                lib.makeBinPath [
                  pkgs.xdotool
                  media
                  (pkgs.python3.withPackages (p: [
                    p.pyatspi
                    p.pygobject3
                    p.dbus-python
                  ]))
                ]
              }:$PATH"
              export GI_TYPELIB_PATH="${
                lib.makeSearchPath "lib/girepository-1.0" [
                  pkgs.gobject-introspection
                  pkgs.at-spi2-core
                  pkgs.glib
                ]
              }"
              export XDG_DATA_DIRS="${pkgs.at-spi2-core}/share"
              # dbus-broker needs systemd, which the isolated test session lacks.
              export ATSPI_DBUS_IMPLEMENTATION=dbus-daemon
              XDG_RUNTIME_DIR=$(mktemp -d)
              export XDG_RUNTIME_DIR
              trap 'rm -rf "$XDG_RUNTIME_DIR"' EXIT
              ${lib.getExe pkgs.xvfb-run} -a -s '-screen 0 1600x1000x24' ${pkgs.dbus}/bin/dbus-run-session -- bash tests/atspi-session.sh
            '';
          };
          devShells.default = pkgs.mkShell {
            packages = [
              zig
              nixfmt
              pkgs.sdl3
              pkgs.sdl3-ttf
              pkgs.pkg-config
              pkgs.luau
              pkgs.luau-lsp
              media
            ]
            ++ accessibility;
          };
        };
    in
    {
      packages = each (pkgs: (config pkgs).packages);
      checks = each (pkgs: (config pkgs).checks);
      formatter = each (pkgs: (config pkgs).formatter);
      apps = each (pkgs: (config pkgs).apps);
      devShells = each (pkgs: (config pkgs).devShells);
    };
}
