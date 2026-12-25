{ lib, config, inputs, pkgs, username, hostname, ... }:

let
  secrets = [
    "service-access-host"
    "service-access-key"
    "nixpkgs-review"
    "kronor-openvpn-staging"
    "kronor-openvpn-production"
    "rbw-email"
    "rbw-base-url"
    "cachix-auth-token"
    "atuin-key"
    "wifi-env"
    # Private ssh host blocks (homelab/cloud IPs + usernames), Include'd
    # from the HM-managed ~/.ssh/config (modules/home-manager/ssh.nix)
    "ssh-config-private"
    # rclone gdrive OAuth fields, injected into ~/.config/rclone/rclone.conf
    # by programs.rclone (modules/home-manager/rclone.nix). User-readable
    # (defaultPermissions) since rclone-config.service runs as the user.
    "rclone-gdrive-client-id"
    "rclone-gdrive-client-secret"
    "rclone-gdrive-token"
    "mbient-url"
    "mbient-token"
  ];
  defaultPermissions = secret: {
    ${secret} = {
      mode = "0440";
      owner = config.users.users.${username}.name;
      group = config.users.users.${username}.group;
    };
  };

  # rbw-agent's pinentry. Serves the master password from the login keyring
  # (PAM-unlocked at login, same mechanism gcr-ssh-agent relies on) so the
  # vault unlocks without a prompt — including from display-less contexts
  # like the kronor OTP agent (kronor-home.nix), whose spawned rbw-agent
  # otherwise dies trying to open pinentry-qt with no WAYLAND_DISPLAY.
  # Falls back to interactive pinentry-qt when the keyring has no entry.
  # One-time setup per host:
  #   secret-tool store --label='rbw master password' service rbw
  rbwPinentry = pkgs.writeShellScript "pinentry-rbw" ''
    # glib's bus fallback covers this, but only when XDG_RUNTIME_DIR is set;
    # pin the address so keyring lookups also work from odd contexts.
    export DBUS_SESSION_BUS_ADDRESS="''${DBUS_SESSION_BUS_ADDRESS:-unix:path=/run/user/$(${pkgs.coreutils}/bin/id -u)/bus}"

    if password=$(${pkgs.libsecret}/bin/secret-tool lookup service rbw) \
      && [ -n "$password" ]; then
      # Assuan wants %, CR, LF percent-escaped; % is the only one that can
      # survive a secret-tool round-trip.
      escaped=''${password//%/%25}
      printf 'OK pinentry-rbw ready\n'
      while IFS=' ' read -r command _; do
        case $command in
          GETPIN) printf 'D %s\nOK\n' "$escaped" ;;
          BYE) printf 'OK\n'; exit 0 ;;
          *) printf 'OK\n' ;;
        esac
      done
    else
      exec ${pkgs.pinentry-qt}/bin/pinentry-qt "$@"
    fi
  '';

  # Same Electron/os_crypt trap the obsidian wrapper documents at length in
  # overlays/packages.nix: XDG_CURRENT_DESKTOP is "sway", so Chromium's
  # desktop-environment detection returns OTHER and safeStorage silently falls
  # back to the `basic` plaintext store — the app then reports no system
  # keyring and refuses to persist the sign-in. Pinning the backend skips
  # detection. libsecret-0.21.7 is already in the bundled Electron's RUNPATH
  # and services.gnome.gnome-keyring (below) owns org.freedesktop.secrets, so
  # the flag is all that's missing. Wrapped here rather than in the overlay
  # because the package comes from a flake input, not from nixpkgs.
  claudeDesktop = let
    upstream =
      inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop;
  in pkgs.symlinkJoin {
    name = "claude-desktop-libsecret";
    paths = [ upstream ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    # With a single input path symlinkJoin points $out/bin at the store
    # directory wholesale, and wrapProgram can't mv the binary aside inside
    # it. Rebuild bin as a real directory of symlinks first.
    postBuild = ''
      rm -rf $out/bin
      mkdir -p $out/bin
      ln -s ${upstream}/bin/* $out/bin/
      wrapProgram $out/bin/claude-desktop \
        --add-flags "--password-store=gnome-libsecret"
    '';
  };

in {

  sops = {
    defaultSopsFile = ./sops/secrets.yaml;
    # The root of trust: each host's age key is derived from its SSH host
    # key. This is the sops-nix default, made explicit so the dependency is
    # visible — no secrets decrypt without this key, and a new host must be
    # bootstrapped into .sops.yaml (repo root) first (see README "New host
    # bootstrap"). Under impermanence this becomes /persist/etc/ssh/....
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
    secrets =
      lib.foldl' lib.mergeAttrs { } (builtins.map defaultPermissions secrets)
      // {
        # Decrypted into /run/secrets-for-users *before* users are created,
        # so it can't carry the user-owned defaultPermissions the secrets
        # above use — hence declared separately. Per-host key so each
        # machine has its own password.
        "user-password-${hostname}".neededForUsers = true;
      };

    # ~/.config/rbw/config.json (symlinked by modules/home-manager/rbw.nix).
    # Rendered here because the account email and vault URL stay out of the
    # public repo and the world-readable nix store.
    templates."rbw-config.json" = {
      owner = config.users.users.${username}.name;
      content = builtins.toJSON {
        email = config.sops.placeholder.rbw-email;
        base_url = config.sops.placeholder.rbw-base-url;
        # rbw-agent keeps the vault key in memory this long, so the master
        # password is fetched once per boot instead of on every invocation.
        lock_timeout = 2592000; # 30 days
        pinentry = "${rbwPinentry}";
      };
    };
  };

  # Desktop overlay stack, shared by every host that imports base.nix
  # (yggdrasil stays lean and doesn't; see flake.nix).
  nixpkgs.overlays = [
    inputs.nur.overlays.default
    inputs.emacs-overlay.overlay
    inputs.nix4vscode.overlays.forVscode
    (import ./overlays)
    (final: prev: {
      unstable = import inputs.nixpkgs-unstable {
        # Pass the bare system string, not pkgs.stdenv.hostPlatform:
        # the latter is an already-elaborated platform attrset from
        # our stable nixpkgs and still carries `linux-kernel`, which
        # 26.11+ unstable removed — re-elaborating it there throws
        # "lib.systems.elaborate: linux-kernel has been removed".
        # The bare string lets unstable elaborate under its own schema.
        localSystem = { inherit (pkgs.stdenv.hostPlatform) system; };
        config = final.config;
      };
    })
  ];

  nixpkgs.config = {
    allowUnfree = true;
    chromium = { enableWideVine = true; };
    permittedInsecurePackages = [
      "xpdf-4.06"
      # Pulled in by bitwarden-desktop (an Electron app). 26.05 ships a
      # bundled Electron that upstream has marked EOL; nothing in our
      # config can bump it independently, so allow it until bitwarden-
      # desktop in nixpkgs moves to a supported Electron. Bump this string
      # when the bundled version changes.
      "electron-39.8.10"
    ];
  };

  nix = {
    package = pkgs.nixVersions.latest;
    # Drop the default NIX_PATH entry for root's channels (doesn't exist on a
    # flake-based system, causing "does not exist, ignoring" warnings) and
    # resolve nixpkgs through the registry instead, pinned to the flake input
    # so legacy tools (nix-shell -p, comma, …) use the system's nixpkgs.
    nixPath = [ "nixpkgs=flake:nixpkgs" ];
    registry.nixpkgs.flake = inputs.nixpkgs;
    extraOptions = ''
      experimental-features = nix-command flakes ca-derivations
      keep-outputs = true
      keep-derivations = true
    '';
    optimise = {
      automatic = true;
      dates = [ "weekly" ];
    };
    settings = {
      auto-optimise-store = true;
      trusted-users = [ "root" config.users.users.${username}.name ];
    };
  };

  programs.nh = {
    enable = true;
    flake = "${config.users.users.${username}.home}/nix-config";
  };

  # The default ssh_config Includes systemd's ssh-proxy drop-in from the
  # store. Inside claude-desktop's bubblewrap FHS env, root-owned store files
  # show up as owned by nobody, so ssh rejects that include with "Bad owner or
  # permissions" and the app's SSH connections fail. The proxy only serves
  # `ssh unix/…`, `vsock/…` and `.host` targets, which nothing here uses.
  programs.ssh.systemd-ssh-proxy.enable = false;

  # KDE Connect (home-manager services.kdeconnect) discovers and pairs over
  # 1714-1764; HM can't open NixOS firewall ports, so without this the phone
  # can't reach the laptop over the LAN.
  networking.firewall = lib.mkIf
    (config.home-manager.users.${username}.services.kdeconnect.enable or false)
    (let range = [{ from = 1714; to = 1764; }];
    in {
      allowedTCPPortRanges = range;
      allowedUDPPortRanges = range;
    });

  time.timeZone = "Europe/Stockholm";

  # Select internationalisation properties.
  i18n.defaultLocale = "en_GB.UTF-8";

  environment = {
    systemPackages = [
      pkgs.android-file-transfer
      pkgs.binutils
      pkgs.docker-compose
      pkgs.git
      pkgs.libsecret
      pkgs.ncdu
      pkgs.ntfs3g
      pkgs.openjdk
      pkgs.openssl
      pkgs.sops
      pkgs.stow
      pkgs.tcpdump
      pkgs.traceroute
      pkgs.usbutils
      pkgs.vim
      pkgs.yubikey-personalization
      pkgs.bitwarden-desktop
      pkgs.kdePackages.kdenlive
      pkgs.nfs-utils
      pkgs.bitwarden-cli
      pkgs.xpdf
      inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code
      # The official Claude desktop app (Chat + Cowork + Claude Code), repacked
      # from Anthropic's signed .deb. Not in nixpkgs — the init PR (#537215) has
      # sat open since June — so it comes from the same input as claude-code.
      # Cowork runs each session in a QEMU/KVM VM and so additionally wants
      # qemu/ovmf/virtiofsd plus a user in the kvm group; the Chat and Claude
      # Code tabs don't need any of that, so none of it is configured here.
      claudeDesktop
    ];
    # Qt style is now configured per-session via the home-manager qt module
    # (modules/home-manager/qt.nix → Adwaita-Dark) and re-asserted at the
    # system level for sway-exec'd apps via the NixOS qt module
    # (modules/nixos/wayland-session.nix → qt.style = "adwaita-dark", which
    # writes QT_STYLE_OVERRIDE into /etc/pam/environment). The previous
    # `QT_STYLE_OVERRIDE = "gtk2"` here loaded qtstyleplugins-style-gtk2 for
    # Qt5 apps, but that plugin doesn't exist for Qt6 — KF6 apps saw it,
    # rejected it as "invalid style override", and fell back to Fusion.
    variables = { };
  };

  security.pam.services.lightdm.enableGnomeKeyring = true;
  # Same unlock for TTY logins (the `login` PAM service), so the keyring —
  # and with it the gcr ssh-agent's stored passphrases — is available
  # without a GUI session.
  security.pam.services.login.enableGnomeKeyring = true;
  security.rtkit.enable = true;
  # fwupd-refresh.service (timer-driven LVFS metadata refresh) runs as a
  # sessionless DynamicUser; the refresh-remote polkit action defaults to
  # allow_inactive=no, so the unit fails with "Failed to obtain auth".
  # Allow exactly that action for exactly that user.
  security.polkit.extraConfig = ''
    polkit.addRule(function(action, subject) {
      if (action.id == "org.freedesktop.fwupd.refresh-remote" &&
          subject.user == "fwupd-refresh") {
        return polkit.Result.YES;
      }
    });

    /* logind power actions default to allow_inactive=auth_admin_keep, and
       with two seat sessions alive (i3 on lightdm + a TTY compositor —
       routine during the sway migration) the caller's session can be
       flagged inactive: systemctl reboot then blocks forever on a polkit
       auth dialog that never reaches the user (rofi-power-menu swallows
       stderr), the user logs out thinking it's broken, and the lingering
       session makes the lightdm greeter grey out its power buttons
       (CanReboot=challenge). Allow wheel to manage power unconditionally —
       no auth, nothing to hang on, regardless of session active-state. */
    polkit.addRule(function(action, subject) {
      var powerActions = [
        "org.freedesktop.login1.reboot",
        "org.freedesktop.login1.reboot-multiple-sessions",
        "org.freedesktop.login1.power-off",
        "org.freedesktop.login1.power-off-multiple-sessions",
        "org.freedesktop.login1.suspend",
        "org.freedesktop.login1.suspend-multiple-sessions",
        "org.freedesktop.login1.hibernate",
        "org.freedesktop.login1.hibernate-multiple-sessions"
      ];
      if (powerActions.indexOf(action.id) !== -1 &&
          subject.isInGroup("wheel")) {
        return polkit.Result.YES;
      }
    });
  '';

  services = {
    avahi = {
      enable = true;
      nssmdns4 = true;
      settings.publish = {
        disable-publishing = false;
        publish-addresses = true;
      };
    };
    # brightnessctl replaces the removed programs.light/pkgs.light (26.05).
    # Its udev rules chgrp the backlight sysfs nodes to `video` + add group
    # write, granting access without setuid (the user is in `video`). Same
    # access model programs.light had; also what the i3 brightness
    # keybinds rely on. The package must be registered with udev for the
    # rules to apply — installing it to PATH alone wouldn't.
    udev.packages = [ pkgs.yubikey-personalization pkgs.brightnessctl ];
    # MX Brio's HID interface, for brio-mute-led, which the rule also starts in
    # the user manager. Shared because the camera follows the KVM between
    # laptops. GROUP rather than TAG+="uaccess": extraRules sorts after
    # 73-seat-late, too late for uaccess to apply.
    udev.extraRules = ''
      SUBSYSTEM=="hidraw", ATTRS{idVendor}=="046d", ATTRS{idProduct}=="0944", GROUP="video", MODE="0660", SYMLINK+="mx-brio-hid", TAG+="systemd", ENV{SYSTEMD_USER_WANTS}+="brio-mute-led.service"
    '';
    davfs2.enable = true;
    colord.enable = true;
    dbus.packages = [
      pkgs.blueman
      pkgs.gcr_3
      pkgs.seahorse
    ];
    dnsmasq = { enable = true; };
    geoclue2.enable = true;
    openssh = { enable = true; };
    upower = { enable = true; };

    # Thunderbolt device authorization. The firmware runs security level
    # "user", so a TB dock/monitor (Dell U2724DE) gets its DisplayPort tunnel
    # but no USB/PCIe until authorized — keyboard and mouse on the Dell's hub
    # stay dead. bolt authorizes enrolled devices on every plug
    # (`boltctl enroll --policy auto <uuid>` once per device).
    hardware.bolt.enable = true;
    fwupd = { enable = true; };
    libinput = { enable = true; };
    gvfs = { enable = true; };
    gnome.gnome-keyring.enable = true;
    # The ssh-agent: auto-discovers keys in ~/.ssh, stores their
    # passphrases in the keyring on first use, and serves them in every
    # later session once PAM unlocks the keyring at login (GUI or TTY).
    # Replaces Bitwarden as the default agent (manual GUI unlock, no TTY);
    # Bitwarden's own agent socket stays available via
    # BITWARDEN_SSH_AUTH_SOCK (modules/home/home.nix) for vault-held keys.
    gnome.gcr-ssh-agent.enable = true;
  };

  programs = {
    # gcr-ssh-agent is the agent now; its module asserts this is off
    # (only one agent can own the socket).
    ssh.startAgent = false;
    # Opt-in since 26.11. Needed by the rclone mounts
    # (modules/home-manager/systemd.nix, which asserts it).
    fuse.enable = true;
    zsh = { enable = true; };
    seahorse = { enable = true; };
  };

  modules = {
    audio.enable = true;

    bluetooth.enable = true;

    boot.enable = true;

    displayManager.enable = true;

    docker.enable = true;

    fonts.enable = true;

    lidSuspend.enable = true;

    networking = {
      enable = true;
      networkManager = {
        enable = true;
        wifi = {
          macAddressRandomization = "random";
          # SSIDs and PSKs both come from the wifi-env sops secret via
          # $VAR substitution, so neither is visible in the repo.
          profiles = {
            home = {
              connection = {
                id = "home";
                type = "wifi";
              };
              wifi.ssid = "$WIFI_HOME_SSID";
              wifi-security = {
                key-mgmt = "wpa-psk";
                psk = "$WIFI_HOME_PSK";
              };
            };
            home-5ghz = {
              connection = {
                id = "home-5ghz";
                type = "wifi";
              };
              wifi.ssid = "$WIFI_HOME_5GHZ_SSID";
              wifi-security = {
                key-mgmt = "wpa-psk";
                psk = "$WIFI_HOME_PSK";
              };
            };
            fika = {
              connection = {
                id = "fika";
                type = "wifi";
              };
              wifi.ssid = "$WIFI_FIKA_SSID";
              wifi-security = {
                key-mgmt = "wpa-psk";
                psk = "$WIFI_FIKA_PSK";
              };
            };
            office-guest = {
              connection = {
                id = "office-guest";
                type = "wifi";
              };
              wifi.ssid = "$WIFI_OFFICE_GUEST_SSID";
              wifi-security = {
                key-mgmt = "wpa-psk";
                psk = "$WIFI_OFFICE_GUEST_PSK";
              };
            };
          };
        };
      };
      firewall = { enable = true; };
      extraHosts = ''
        127.0.0.1 avarda.local
        127.0.0.1 bankid.local
        127.0.0.1 swish.local
        127.0.0.1 mss.swish.local
        127.0.0.1 status.swish.local
        127.0.0.1 mobilepay.local
        127.0.0.1 uc.local
        127.0.0.1 mock.local
        127.0.0.1 finsharkauth.local
        127.0.0.1 finsharkapi.local
        127.0.0.1 boozt.finance.local
        127.0.0.1 reepay.local
        127.0.0.1 reepay.checkout.local
        127.0.0.1 braintree.local
        127.0.0.1 slack.local
        127.0.0.1 paypal.local
        127.0.0.1 valitor.local
        127.0.0.1 clearhaus.local
        127.0.0.1 enablebanking.local
        127.0.0.1 przelewy24.local
        127.0.0.1 api.nordeaopenbanking.local
        127.0.0.1 trustly.local
      '';
    };

    openrazer.enable = true;
    printing.enable = true;
    tailscale.enable = true;
    touchegg.enable = true;
    xserver.enable = true;
    # Phase 1 of i3 → SwayFX migration. `enable` installs Wayland userspace
    # tools (swayfx, kanshi, grim, etc.) without touching lightdm's session
    # list — safe to switch into without rebooting.
    # `registerSession` registers sway as a login session, sets up xdg-portal
    # and PAM for swaylock; flipping this requires `systemctl restart
    # display-manager` or a reboot BEFORE logging out (see
    # modules/nixos/wayland-session.nix for why).
    wayland = {
      enable = true;
      # registerSession defaults to false here — that's the lightdm + i3
      # recovery generation. Each host opts into the greetd picker in its
      # own file. mkDefault lets
      # the host file override without needing mkForce there.
      registerSession = lib.mkDefault false;
    };
    editors.vscode.enable = true;

    memorySafeguards.enable = true;
  };

  # Passwords are declarative: the yescrypt hash lives in sops
  # (user-password-<hostname>, one per machine), so `passwd` changes are
  # reverted on rebuild — rotate by updating the secret instead. Root has
  # no declared password and is therefore locked; recovery/admin goes
  # through sudo (wheel).
  users.mutableUsers = false;
  users.users.${username} = {
    isNormalUser = true;
    hashedPasswordFile = config.sops.secrets."user-password-${hostname}".path;
    extraGroups = [
      # "adbusers" dropped: programs.adb (which created this group) was
      # removed in 26.05; systemd 258 grants adb device access via uaccess,
      # so the group is gone and listing it would warn.
      "audio"
      "docker"
      "i2c"
      "keys"
      "networkmanager"
      "plugdev"
      "video"
      "wheel"
    ]; # Enable ‘sudo’ for the user.
    shell = pkgs.zsh;
  };

  system.activationScripts.diff = ''
    if [[ -e /run/current-system ]]; then
      ${pkgs.nix}/bin/nix store diff-closures /run/current-system "$systemConfig"
    fi
  '';

  zramSwap.enable = true;

  # for mounting NFS shares
  boot.supportedFilesystems = [ "nfs" ];

  # DDC/CI monitor control (ddcutil): loads i2c-dev and grants the i2c
  # group access to /dev/i2c-*, so no sudo needed (user is in i2c above).
  hardware.i2c.enable = true;

  # Cap the systemd journal. Default is min(10% of disk, 4G) = 4G here,
  # which held ~41 days. After de-noising waybar + Docker logs the rate
  # is ~12-15 MB/day, so 1G keeps ~2 months of useful history.
  services.journald.settings.Journal.SystemMaxUse = "1G";
}
