{ config, pkgs, lib, ... }:

{
  options = { };

  config = {
    services.kdeconnect = {
      enable = true;
      indicator = true;
    };
    # Anti-race override: same as kanshi/blueman/waybar. Sway exec starts
    # kdeconnect in sway's process env where WAYLAND_DISPLAY is set.
    systemd.user.services.kdeconnect.Install.WantedBy = lib.mkForce [ ];
    systemd.user.services.kdeconnect-indicator.Install.WantedBy = lib.mkForce [ ];

    # kdeconnect-app (26.08) treats QT_STYLE_OVERRIDE=adwaita-dark (the NixOS
    # qt.style) as a QML style and dies: 'module "adwaita-dark" is not
    # installed'. Same-named entry shadows the package's for rofi drun.
    xdg.desktopEntries."org.kde.kdeconnect.app" = {
      name = "KDE Connect";
      genericName = "Device Synchronization";
      icon = "kdeconnect";
      exec = "${pkgs.coreutils}/bin/env -u QT_STYLE_OVERRIDE ${pkgs.kdePackages.kdeconnect-kde}/bin/kdeconnect-app";
      terminal = false;
      categories = [ "Qt" "KDE" "Network" ];
    };
  };
}
