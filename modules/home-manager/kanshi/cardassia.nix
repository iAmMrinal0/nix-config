{ lib, pkgs, ... }:

let
  edp = {
    status = "enable";
    mode = "2560x1600@90.001Hz";
    scale = 1.0;
    position = "0,0";
  };
  # kanshi 1.8+ matches description criteria with fnmatch(3) against
  # "make model serial" — no substring fallback, so without the trailing
  # glob a criteria that omits the serial never matches.
  dellP2720DId = "Dell Inc. DELL P2720D *"; # Copenhagen office (current desk)
  dellUP2716DId = "Dell Inc. DELL UP2716D *"; # Copenhagen office (old desk)
  dellU2724DEId = "Dell Inc. DELL U2724DE *"; # home
  samsungS34C65VId = "Samsung Electric Company S34C65xV *"; # Copenhagen office (curved ultrawide)
  # Office DisplayLink dock (bzt-alt).
  ls27a600nId = "Samsung Electric Company LS27A600N *"; # centre
  ls27a600uId = "Samsung Electric Company LS27A600U *"; # left
in {
  # Lid open at home: panel on, Dell to its right (see lidSync in kanshi.nix).
  lidOpenProfile = "home-laptop-left";
  profiles = {
    default = {
      outputs = [
        ({ criteria = "eDP-1"; } // edp)
      ];
    };
    bzt-cph = {
      outputs = [
        {
          criteria = dellP2720DId;
          status = "enable";
          mode = "2560x1440@59.951Hz";
          position = "0,0";
        }
        ({ criteria = "eDP-1"; } // edp // { position = "0,1440"; })
      ];
    };
    # Copenhagen office (curved ultrawide): Samsung S34C65xV on top at its max
    # 3440x1440, laptop centered below (ultrawide is 880 px wider).
    # Refresh left off on purpose: kanshi matches modes EXACTLY
    bzt-cph-curved = {
      outputs = [
        {
          criteria = samsungS34C65VId;
          status = "enable";
          mode = "3440x1440";
          position = "0,0";
        }
        ({ criteria = "eDP-1"; } // edp // { position = "440,1440"; })
      ];
    };
    # Office dock (bzt-alt): two Samsungs over DisplayLink/evdi, laptop under
    # the centre monitor.
    bzt-alt = {
      outputs = [
        # LS27A600N: centre
        {
          criteria = ls27a600nId;
          status = "enable";
          mode = "2560x1440@75.00Hz";
          position = "2560,0";
        }
        # LS27A600U: left
        {
          criteria = ls27a600uId;
          status = "enable";
          mode = "2560x1440@74.97Hz";
          position = "0,0";
        }
        ({ criteria = "eDP-1"; } // edp // { position = "2560,1440"; })
      ];
    };
    bzt-cph-bkp = {
      outputs = [
        {
          criteria = dellUP2716DId;
          status = "enable";
          mode = "2560x1440@59.951Hz";
          position = "0,0";
        }
        ({ criteria = "eDP-1"; } // edp // { position = "0,1440"; })
      ];
    };
    # Home: lid closed in a vertical stand, Dell U2724DE (video over DP,
    # USB-C for power) is the only screen, at its max 120 Hz. eDP is
    # disabled so workspaces and the cursor don't land on the hidden panel.
    home = {
      outputs = [
        {
          criteria = dellU2724DEId;
          status = "enable";
          mode = "2560x1440@120.000Hz";
          position = "0,0";
        }
        { criteria = "eDP-1"; status = "disable"; }
      ];
    };
    # Lid open at home: panel on the left, Dell to its right, bottom edges
    # aligned (eDP is 1600 tall vs the Dell's 1440). Named to sort
    # after `home` so `home` stays the hotplug pick; reached via the lid hook
    # (lidOpenProfile above) or `kanshictl switch home-laptop-left`.
    home-laptop-left = {
      outputs = [
        ({ criteria = "eDP-1"; } // edp // { position = "0,0"; })
        {
          criteria = dellU2724DEId;
          status = "enable";
          mode = "2560x1440@120.000Hz";
          position = "2560,160";
        }
      ];
    };
  };
}
