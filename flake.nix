{
  description = " Run a Shadertoy-compatible shader as an animated wallpaper on Wayland ";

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
    self,
    zig2nix,
    nixpkgs,
    alejandra,
    ...
  }: let
    flake-utils = zig2nix.inputs.flake-utils;
  in
    (flake-utils.lib.eachDefaultSystem (system: let
      env = zig2nix.outputs.zig-env.${system} {
        zig = zig2nix.outputs.packages.${system}.zig-0_15_2;
      };
      pkgs = env.pkgs;

      # Deps that need to be present when we run 'zig build'
      zigBuildDeps = with env.pkgs; [
        wayland-protocols
        wayland-scanner
      ];

      appDeps =
        zigBuildDeps
        ++ (with env.pkgs; [
          wayland
          libglvnd
        ]);
    in
      with env.pkgs.lib; rec {
        # Produces clean binaries meant to be ship'd outside of nix
        # nix build .#foreign
        packages.foreign = env.package {
          src = cleanSource ./.;

          # Packages required for compiling
          nativeBuildInputs = zigBuildDeps;

          # Packages required for linking
          buildInputs = with env.pkgs; [
            wayland
            libglvnd
          ];

          # We're linking against stuff like libwayland-client.so so we need the system
          # libc
          zigPreferMusl = false;
        };

        # nix build .
        packages.default = packages.foreign.override (attrs: {
          nativeBuildInputs = attrs.nativeBuildInputs;

          # Libraries required for runtime
          # These packages will be added to the LD_LIBRARY_PATH
          zigWrapperLibs = attrs.buildInputs or [];
        });

        # Keep the audio tools' larger closure out of the default package.
        packages.audio = packages.default.override (_: {
          zigWrapperArgs = optionals pkgs.stdenv.hostPlatform.isLinux [
            "--suffix"
            "PATH"
            ":"
            (makeBinPath [pkgs.wireplumber pkgs.pipewire])
          ];
        });

        # Desktop is opt-in: no Rune dependency in the renderer or portable bundle.
        packages.${
          if pkgs.stdenv.isLinux
          then "desktop"
          else null
        } = pkgs.callPackage ./nix/desktop.nix {
          renderer = packages.audio;
        };

        # For bundling with nix bundle for running outside of nix
        # example: https://github.com/ralismark/nix-appimage
        apps.bundle = {
          type = "app";
          program = "${packages.foreign}/bin/papertoy";
          meta.description = "Run a Shadertoy-compatible shader as an animated wallpaper on Wayland";
        };

        # nix run .#build
        apps.build = env.app appDeps "zig build \"$@\"";

        # nix run .#zig2nix
        apps.zig2nix = env.app zigBuildDeps "zig2nix \"$@\"";

        # nix run .#format
        apps.format =
          env.app [
            alejandra.defaultPackage.${system}
          ] ''
            alejandra ./flake.nix ./nix/home-manager.nix ./tests/home-manager.nix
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
            ${pkgs.lib.getExe alejandra.defaultPackage.${system}} --check ${./flake.nix} ${./nix/home-manager.nix} ${./tests/home-manager.nix}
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
      }))
    // {
      homeManagerModules.default = import ./nix/home-manager.nix self;
      homeManagerModules.papertoy = self.homeManagerModules.default;
    };
}
