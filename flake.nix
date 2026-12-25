{
  description = "Run a Shadertoy-compatible shader as an animated wallpaper on Wayland or X11";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    zig2nix = {
      url = "github:Cloudef/zig2nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    alejandra = {
      url = "github:kamadorueda/alejandra/4.0.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    zig2nix,
    alejandra,
    ...
  }: let
    flake-utils = zig2nix.inputs.flake-utils;
  in
    flake-utils.lib.eachDefaultSystem (system: let
      env = zig2nix.outputs.zig-env.${system} {
        zig = zig2nix.outputs.packages.${system}.zig-0_15_2;
      };
      pkgs = env.pkgs;

      # Deps that need to be present when we run 'zig build'
      zigBuildDeps = with env.pkgs;
        [
          wayland-protocols
          wayland-scanner
          pkg-config
        ]
        ++ pkgs.lib.optional pkgs.stdenv.hostPlatform.isLinux pkgs.pipewire.dev;

      # zig2nix's build app adds only direct pkg-config paths. X11's
      # metadata also needs these (the dev shell gets them transitively).
      x11PkgConfigDeps = with pkgs; [xorgproto libxcb libxau libxdmcp];

      # Keep case folding available without adding a shared library dependency
      # to the foreign binary.
      utf8procStatic = pkgs.utf8proc.override {enableStatic = true;};
      runtimeDeps = with pkgs; [
        wayland
        libglvnd
        libpng
        utf8procStatic
        libx11
        libxrandr
        libxext
        libxrender # Xrandr.h includes Xrender.h.
      ];
    in
      with env.pkgs.lib; rec {
        # Produces clean binaries meant to be ship'd outside of nix
        # nix build .#foreign
        packages.foreign = env.package {
          src = cleanSource ./.;

          # Packages required for compiling
          nativeBuildInputs = zigBuildDeps;

          # Packages required for linking
          buildInputs = runtimeDeps;
          disallowedRequisites = optionals pkgs.stdenv.hostPlatform.isLinux [pkgs.pipewire.dev pkgs.pipewire.out];

          # We're linking against stuff like libwayland-client.so so we need the system
          # libc
          zigPreferMusl = false;
          postInstall = ''
            install -Dm644 ${utf8procStatic.src}/LICENSE.md "$out/share/licenses/papertoy/utf8proc-LICENSE.md"
          '';
        };

        # nix build .
        packages.default = packages.foreign.override (attrs: {
          nativeBuildInputs = attrs.nativeBuildInputs;

          # Libraries required for runtime
          # These packages will be added to the LD_LIBRARY_PATH
          zigWrapperLibs = filter (dep: dep != utf8procStatic) (attrs.buildInputs or []);
        });

        # Keep the audio tools' larger closure out of the default package.
        packages.audio = packages.default.override (_: {
          disallowedRequisites = optional pkgs.stdenv.hostPlatform.isLinux pkgs.pipewire.dev;
          zigWrapperArgs = optionals pkgs.stdenv.hostPlatform.isLinux [
            "--suffix"
            "PATH"
            ":"
            (makeBinPath [pkgs.wireplumber pkgs.pipewire])
          ];
        });

        # For bundling with nix bundle for running outside of nix
        # example: https://github.com/ralismark/nix-appimage
        apps.bundle = {
          type = "app";
          program = "${packages.foreign}/bin/papertoy";
          meta.description = "Run a Shadertoy-compatible shader as an animated wallpaper on Wayland or X11";
        };

        # nix run .#build
        apps.build = env.app (zigBuildDeps ++ runtimeDeps ++ x11PkgConfigDeps) "zig build \"$@\"";

        # nix run .#zig2nix
        apps.zig2nix = env.app zigBuildDeps "zig2nix \"$@\"";

        # nix run .#format
        apps.format =
          env.app [
            alejandra.defaultPackage.${system}
          ] ''
            alejandra ./flake.nix
            zig fmt .
          '';

        # nix develop
        devShells.default = env.mkShell {
          # Packages required for compiling, linking and running
          # Libraries added here will be automatically added to the LD_LIBRARY_PATH and PKG_CONFIG_PATH
          nativeBuildInputs =
            []
            ++ packages.default.nativeBuildInputs
            ++ packages.default.buildInputs
            ++ packages.default.zigWrapperLibs;
        };

        checks.nix-format =
          pkgs.runCommand "nix-format" {
            nativeBuildInputs = [
              alejandra.defaultPackage.${system}
            ];
          } ''
            mkdir -p $out
            ${pkgs.lib.getExe alejandra.defaultPackage.${system}} --check ${./flake.nix}
          '';
        checks.zig-format =
          pkgs.runCommand "zig-format" {
            nativeBuildInputs = [
              env.zig
            ];
          } ''
            mkdir -p $out
            ${pkgs.lib.getExe env.zig} fmt --check ${./.}
          '';
      });
}
