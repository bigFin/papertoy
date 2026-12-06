papertoy: {
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.papertoy;
in {
  options.programs.papertoy = {
    enable = lib.mkEnableOption "Papertoy Settings and tray on Linux Wayland";

    startInTray = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Start Papertoy in the tray at graphical sign-in without opening
        Settings or automatically restoring a saved wallpaper. Has no effect
        unless Papertoy is enabled.
      '';
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = papertoy.packages.${pkgs.stdenv.hostPlatform.system}.desktop;
      defaultText = lib.literalExpression "papertoy.packages.\${pkgs.stdenv.hostPlatform.system}.desktop";
      description = ''
        Papertoy desktop package to install. It must provide
        `bin/papertoy-desktop`, including support for `--tray-only`.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      assertions = [
        {
          assertion = pkgs.stdenv.hostPlatform.isLinux;
          message = "programs.papertoy is supported only on Linux Wayland.";
        }
      ];
    }
    (lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
      home.packages = [cfg.package];

      systemd.user.services.papertoy-tray = lib.mkIf cfg.startInTray {
        Unit = {
          Description = "Papertoy desktop tray";
          PartOf = ["graphical-session.target"];
          After = ["graphical-session-pre.target"];
          # Home Manager's sd-switch would otherwise start this service on
          # activation if the graphical session target is already active.
          RefuseManualStart = true;
        };
        Service = {
          ExecStart = "${cfg.package}/bin/papertoy-desktop --tray-only";
          Restart = "no";
        };
        Install.WantedBy = ["graphical-session.target"];
      };

      # Keep this out of the writable wallpaper profile directory: that
      # location can also belong to a standalone renderer configuration.
      xdg.configFile."papertoy-desktop/start-in-tray-managed" = lib.mkIf cfg.startInTray {
        text = "";
      };
    })
  ]);
}
