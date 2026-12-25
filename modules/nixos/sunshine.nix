{ config, lib, ... }:

with lib;

let cfg = config.modules.sunshine;
in {
  options.modules.sunshine = {
    enable = mkEnableOption "Sunshine game-stream host for Moonlight clients";
  };

  # Hardware encoding needs no extra graphics packages here: nixos-hardware's
  # common-gpu-intel already ships intel-media-driver (VAAPI) and vpl-gpu-rt
  # (QSV). Apps and settings are left to the web UI (https://localhost:47990),
  # since setting either option declaratively locks that part of the UI.
  #
  # Under sway, Sunshine 2026.914's capture auto-detect hangs at startup after
  # the portal probe (no RemoteDesktop portal on wlr): no ports, no web UI.
  # Fix lives in the web-UI config, ~/.config/sunshine/sunshine.conf:
  #   capture = kms
  # (Web UI: Configuration → Advanced → Force a Specific Capture Method.)
  config = mkIf cfg.enable {
    services.sunshine = {
      enable = true;
      autoStart = true;
      # KMS capture needs CAP_SYS_ADMIN; wlr-screencopy is the fallback.
      capSysAdmin = true;
      openFirewall = true;
    };
  };
}
