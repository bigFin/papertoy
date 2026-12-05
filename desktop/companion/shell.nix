{ pkgs ? import <nixpkgs> {} }:
pkgs.mkShell {
  nativeBuildInputs = [ pkgs.pkg-config pkgs.cargo pkgs.rustc ];
  buildInputs = [ pkgs.wayland pkgs.libxkbcommon ];
  # Rune/winit, font-kit and wgpu load libraries on demand. A compositor's clean
  # client environment must not depend on the user's LD_LIBRARY_PATH or dev shell.
  PAPERTOY_RUNE_RUNPATH = pkgs.lib.makeLibraryPath [
    pkgs.wayland pkgs.libxkbcommon pkgs.fontconfig pkgs.vulkan-loader
  ];
}
