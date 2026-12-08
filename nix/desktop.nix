{
  lib,
  stdenv,
  runCommand,
  makeWrapper,
  makeDesktopItem,
  mesa,
  bubblewrap,
  coreutils,
  glsl_analyzer,
  renderer,
}: let
  # Rune uses if-let guards, unavailable in the renderer's Rust 1.91 pin.
  # Keep the newer compiler and its system libraries private to the companion.
  runePkgs = import (builtins.fetchTarball {
    url = "https://github.com/NixOS/nixpkgs/archive/e713fda5ec9fad59317d86214b1ee646a11896ea.tar.gz";
    sha256 = "sha256-OKvZpNQnLc24N/vuklyiHDYmFT4ZQRb5b3Rovh1/Hkg=";
  }) {inherit (stdenv.hostPlatform) system;};
  version = (builtins.fromTOML (builtins.readFile ../desktop/companion/Cargo.toml)).package.version;
  companion = runePkgs.rustPlatform.buildRustPackage {
    pname = "papertoy-companion";
    inherit version;
    src = lib.fileset.toSource {
      root = ../desktop;
      fileset = lib.fileset.unions [
        ../desktop/companion/Cargo.toml
        ../desktop/companion/Cargo.lock
        ../desktop/companion/build.rs
        ../desktop/companion/src
        ../desktop/companion/examples
        ../desktop/profile-store/Cargo.toml
        ../desktop/profile-store/src
      ];
    };
    cargoRoot = "companion";
    buildAndTestSubdir = "companion";
    cargoLock = {
      lockFile = ../desktop/companion/Cargo.lock;
      # All Rune crates and patched dependencies share one git tree.
      outputHashes."rune-0.0.1" = "sha256-y2Ru+wVnbskJnQX5bAynrYLFtXnzYh9aAPMrpvQVLNg=";
    };
    cargoBuildFlags = ["--locked"];
    cargoTestFlags = ["--locked"];
    nativeBuildInputs = [runePkgs.pkg-config];
    buildInputs = with runePkgs; [wayland libxkbcommon];
    nativeCheckInputs = [runePkgs.python3];
    # These libraries are dlopened. ELF NEEDED entries alone are insufficient
    # for stdenv's RPATH shrinker; preserve the linker's full native RUNPATH.
    dontPatchELF = true;
    env.PAPERTOY_RUNE_RUNPATH = lib.makeLibraryPath (with runePkgs; [wayland libxkbcommon fontconfig vulkan-loader]);
    # A content-addressed, read-only directory, independent of the user's library.
    env.PAPERTOY_EXAMPLE_DIR = assert builtins.readFile ../desktop/companion/examples/Tidelines.glsl == builtins.readFile ../src/tidelines.glsl; "${../desktop/companion/examples}";
    postPatch = ''
      # Rune 40eb4ae's AT-SPI exports can fall behind GetChildren when a
      # scroll changes clipping for descendants absent from the tree delta.
      # Patch the private writable vendor copy, not the lock or store input.
      patch -d "$cargoDepsCopy" -p1 --fuzz=0 < ${./rune-atspi-exports.patch}
      # importCargoLock vendors individual crates, not their original sibling
      # layout. Point Rune's bundled font references at the same pinned crate.
      substituteInPlace "$cargoDepsCopy/rune-text-0.0.1/src/fonts/default_fonts.rs" \
        --replace-fail '../../../rune/assets/' '../../../rune-0.0.1/assets/'
      chmod +x companion/src/controller/mock_renderer.py
      patchShebangs --build companion/src/controller/mock_renderer.py
    '';
  };
  entry = makeDesktopItem {
    name = "io.github.bigFin.PapertoyDesktop";
    desktopName = "Papertoy Settings";
    comment = "Choose a Wayland shader wallpaper and manage playback settings";
    exec = "@launcher@";
    icon = "io.github.bigFin.PapertoyDesktop";
    categories = ["Settings" "DesktopSettings"];
    startupNotify = true;
    terminal = false;
  };
in
  runCommand "papertoy-desktop-${version}" {
    nativeBuildInputs = [makeWrapper];
    meta = {
      description = "Opt-in settings and tray for the Papertoy Wayland wallpaper renderer";
      mainProgram = "papertoy-desktop";
      platforms = lib.platforms.linux;
      license = lib.licenses.gpl3Only;
    };
  } ''
    mkdir -p "$out/bin" "$out/share/applications"
    mkdir -p "$out/libexec"
    install -Dm644 ${../desktop/companion/src/art/papertoy.svg} \
      "$out/share/icons/hicolor/scalable/apps/io.github.bigFin.PapertoyDesktop.svg"
    symbolic="$out/share/icons/hicolor/scalable/apps/io.github.bigFin.PapertoyDesktop-symbolic.svg"
    # Keep the same dots, without the launcher tile. A panel that loads the
    # SVG without recoloring gets white dots, just like the tray pixmap.
    sed '/id="launcher-background"/d' ${../desktop/companion/src/art/papertoy.svg} > "$symbolic"
    notices="$out/share/licenses/papertoy-desktop"
    install -Dm644 ${../LICENSE} "$notices/PaperToy-GPL-3.0.txt"
    install -m644 ${../desktop/companion/notices}/* "$notices/"
    substitute ${./validate-glsl.sh} "$out/libexec/validate-glsl" \
      --replace-fail '@shell@' '${stdenv.shell}' \
      --replace-fail '@bwrap@' '${lib.getExe bubblewrap}' \
      --replace-fail '@readlink@' '${coreutils}/bin/readlink' \
      --replace-fail '@formatter@' '${lib.getExe glsl_analyzer}' \
      --replace-fail '@mesaVendor@' '${mesa}/share/glvnd/egl_vendor.d/50_mesa.json' \
      --replace-fail '@renderer@' '${renderer}/bin/papertoy'
    chmod +x "$out/libexec/validate-glsl"
    makeWrapper ${companion}/bin/papertoy-companion "$out/bin/papertoy-desktop" \
      --set PAPERTOY_PREVIEW_HELPER "$out/libexec/validate-glsl" \
      --add-flags "--validator $out/libexec/validate-glsl" \
      --add-flags '--renderer ${renderer}/bin/papertoy'
    makeWrapper ${companion}/bin/papertoy-companion "$out/bin/papertoy-screensaver" \
      --add-flags '--launch-screensaver --renderer ${renderer}/bin/papertoy'
    substitute ${entry}/share/applications/io.github.bigFin.PapertoyDesktop.desktop \
      "$out/share/applications/io.github.bigFin.PapertoyDesktop.desktop" \
      --replace-fail '@launcher@' "$out/bin/papertoy-desktop"
  ''
