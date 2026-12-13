{ lib, pkgs, ... }:

# Profiles for betazed (T480). Mirrors autorandr/betazed.nix profiles in kanshi
# format. Identifiers are derived from the autorandr EDIDs (Dell U2724DE). Verify on first sway boot via:
#   swaymsg -t get_outputs
# and adjust the `criteria` strings to match exactly.
let
  t480 = {
    status = "enable";
    mode = "1920x1080@60.02Hz";
    position = "0,0";
  };
  dellU2724DE = {
    status = "enable";
    mode = "2560x1440@120.00Hz";
    position = "0,0";
    # 27" 2K panel ≈ 109 DPI. Scale = 1.0 keeps native pixel mapping —
    # text is small but XWayland apps stay sharp. Try 1.1 if UI feels
    # cramped.
    scale = 1.0;
  };
  # Trailing glob: kanshi 1.8+ fnmatch()es criteria against
  # "make model serial" with no substring fallback.
  dellId = "Dell Inc. DELL U2724DE *";
in {
  # Lid open at home: panel on, Dell to its right (see lidSync in kanshi.nix).
  lidOpenProfile = "laptop-left";
  profiles = {
    default = {
      outputs = [
        ({ criteria = "eDP-1"; } // t480)
      ];
    };
    # Home: lid closed in a vertical stand, the Dell is the only screen.
    # eDP is disabled so workspaces and the cursor don't land on the hidden
    # panel. (Name kept so it still sorts before laptop-left.)
    home-right = {
      outputs = [
        ({ criteria = dellId; } // dellU2724DE // { position = "0,0"; })
        { criteria = "eDP-1"; status = "disable"; }
      ];
    };
    # Manual-only alternate: laptop on the LEFT, Dell to its right. Named
    # `laptop-left` so it sorts AFTER `home-right` alphabetically — kanshi
    # picks the first matching profile on hotplug (see the home-left note
    # below), so `home-right` stays the auto-default and this one is only
    # reachable via `kanshictl switch laptop-left` (i.e. rofi-kanshi).
    # eDP-1 (1920 wide, scale 1.0) sits at 0,0; Dell butts against its
    # right edge at x=1920.
    laptop-left = {
      outputs = [
        ({ criteria = "eDP-1"; } // t480 // { position = "0,0"; })
        ({ criteria = dellId; } // dellU2724DE // { position = "1920,0"; })
      ];
    };
    # NOTE: home-left removed because both home-left and home-right matched
    # the same hardware criteria (same Dell + same eDP, only positions
    # differ), and kanshi alphabetically picked `home-left` first. If you
    # need the alternate layout, either rename this profile so it sorts
    # after `home-right`, or trigger it manually with a different
    # mechanism (e.g. a separate kanshi config invoked via a keybind).
  };
}
