# NixOS config for work laptop (ThinkPad P14s Gen 6,
# Intel Core Ultra 9 285H, 16 cores / 64 GB).
#
# Notable points:
#   - disko owns the disk (LUKS + btrfs + /persist + dormant @root-blank
#     snapshot for staged impermanence) → modules.disk-layout.enable, and
#     NO swapDevices here (the @swap subvolume provides it; zram backs up).
{ config, lib, pkgs, inputs, hostname, username, ... }:

{
  networking.hostName = hostname;
  imports = [
    # nixos-hardware has no lenovo-thinkpad-p14s-intel-gen6 module (Intel
    # stops at gen5; only AMD has gen6), and the gen5 module adds nothing
    # beyond these generic profiles on a modern kernel — so use the common-*
    # set directly.
    inputs.nixos-hardware.nixosModules.common-cpu-intel
    inputs.nixos-hardware.nixosModules.common-gpu-intel
    inputs.nixos-hardware.nixosModules.common-pc-laptop
    inputs.nixos-hardware.nixosModules.common-pc-ssd
    ../base.nix
    ../home.nix
    ../modules/nixos
    ../hardware/${hostname}.nix
  ];

  modules = {
    emacs = {
      enable = false;
      package = pkgs.emacs-unstable;
      defaultEditor = false;
    };

    bluetooth.enable = true;
    # GPT + LUKS + btrfs subvolumes incl. /persist and the dormant
    # @root-blank snapshot (modules/nixos/disk-layout.nix). Also provides
    # the swapfile, so no swapDevices block here (zram from base.nix backs
    # it up). The boot-time root wipe is NOT armed — impermanence is
    # adopted in stages.
    disk-layout.enable = true;
    gc = {
      enable = true;
      method = "nh";
    };
    # GeForce NOW at the native panel res — the Arc iGPU handles it (the
    # launcher otherwise defaults to 1080p for weaker iGPUs).
    gfn = {
      enable = true;
      width = 2560;
      height = 1600;
    };
    nfs.enable = true;
    openrazer.enable = true;
    smb.enable = true;
    # Stream games with Moonlight (modules/nixos/sunshine.nix).
    sunshine.enable = true;
    tailscale.enable = true;
    touchegg.enable = true;

    # Greetd + tuigreet session picker (i3 + sway).
    # Deploy with `nh os boot` + reboot, NOT a live switch (see
    # modules/nixos/wayland-session.nix). Recovery: pick the previous
    # generation from systemd-boot.
    wayland.registerSession = true;
  };

  # Boot-speed trims (see `systemd-analyze`):
  #   - systemd-boot timeout 1s (was 5s); hold Space at boot to reach the menu.
  #   - Skip the network-online wait (~7s): nothing here needs it — the only NFS
  #     mount is automount (noauto + x-systemd.automount). NM still connects in
  #     the background.
  # Bigger remaining costs (firmware POST, LUKS unlock) are BIOS/disk, not here.
  boot.loader.timeout = 1;
  systemd.services.NetworkManager-wait-online.enable = false;

  # This value determines the NixOS release with which your system is to be
  # compatible. Fresh install on 26.05 — never copy an older host's value.
  system.stateVersion = "26.05"; # Did you read the comment?

  # resolutions that aren't detected automatically so add them manually
  services.xserver = {
    monitorSection = ''
      Modeline "2560x1440"  312.25  2560 2752 3024 3488  1440 1443 1448 1493 -hsync +vsync
      Modeline "1920x1080"  173.00  1920 2048 2248 2576  1080 1083 1088 1120 -hsync +vsync
    '';
    deviceSection = ''
      Option "ModeValidation" "AllowNonEdidModes"
    '';
    resolutions = [
      {
        x = 2560;
        y = 1440;
      }
      {
        x = 3840;
        y = 2160;
      }
      {
        x = 1920;
        y = 1080;
      }
    ];
  };

  # Internal speaker fix (P14s Gen 6 / sof-hda-dsp). The card has two mutually
  # exclusive UCM HiFi profiles sharing one analog PCM — one with Headphones
  # (priority 10300), one with Speaker (10200). Both always report available,
  # so WirePlumber picks Headphones even with nothing plugged in and the
  # speakers stay silent. Upstream bug: alsa-ucm-conf#720, pipewire#4976.
  # This hook picks the profile from the Headphones jack instead, inside
  # WirePlumber's own select-profile chain; both profiles keep Mic1+Mic2.
  # Stock selection reruns on EnumProfile changes, which can land before the
  # jack's EnumRoute update (seen on unplug), so EnumRoute changes rerun it too.
  # Profile restore is off: a stored profile outranks this hook, and one manual
  # switch to pro-audio (never enables the speaker amp) stuck across reboots.
  # Restore can only be disabled globally; Bluetooth then gets its best (A2DP).
  services.pipewire.wireplumber.extraScripts."cardassia/jack-profile.lua" = ''
    cutils = require ("common-utils")
    log = Log.open_topic ("s-device")

    SimpleEventHook {
      name = "device/cardassia-jack-profile",
      after = "device/find-stored-profile",
      before = "device/find-preferred-profile",
      interests = {
        EventInterest {
          Constraint { "event.type", "=", "select-profile" },
        },
      },
      execute = function (event)
        if event:get_data ("selected-profile") then
          return
        end
        local device = event:get_subject ()
        local name = device.properties ["device.name"] or ""
        if not name:find ("skl_hda_dsp_generic", 1, true) then
          return
        end

        local headphones = false
        for p in device:iterate_params ("EnumRoute") do
          local route = cutils.parseParam (p, "EnumRoute")
          if route and route.name == "[Out] Headphones" and
              route.available == "yes" then
            headphones = true
          end
        end

        local want = headphones
            and "HiFi (HDMI1, HDMI2, HDMI3, Headphones, Mic1, Mic2)"
            or "HiFi (HDMI1, HDMI2, HDMI3, Mic1, Mic2, Speaker)"
        for p in device:iterate_params ("EnumProfile") do
          local profile = cutils.parseParam (p, "EnumProfile")
          if profile and profile.name == want then
            log:info (device, "cardassia jack profile: " .. want)
            event:set_data ("selected-profile", profile)
            return
          end
        end
      end
    }:register ()

    SimpleEventHook {
      name = "device/cardassia-jack-reselect",
      interests = {
        EventInterest {
          Constraint { "event.type", "=", "device-params-changed" },
          Constraint { "event.subject.param-id", "=", "EnumRoute" },
        },
      },
      execute = function (event)
        local device = event:get_subject ()
        local name = device.properties ["device.name"] or ""
        if name:find ("skl_hda_dsp_generic", 1, true) then
          event:get_source ():call ("push-event", "select-profile", device, nil)
        end
      end
    }:register ()
  '';
  services.pipewire.wireplumber.extraConfig."52-cardassia-speaker-profile" = {
    "wireplumber.settings"."device.restore-profile" = false;
    "wireplumber.components" = [
      {
        name = "cardassia/jack-profile.lua";
        type = "script/lua";
        provides = "custom.cardassia-jack-profile";
      }
    ];
    "wireplumber.profiles".main."custom.cardassia-jack-profile" = "required";
  };

  # Keep Bluetooth headsets (e.g. WH-1000XM3) in A2DP/LDAC: don't auto-switch to
  # the HSP/HFP headset profile when an app opens a mic — voice capture falls
  # back to the laptop mic instead.
  services.pipewire.wireplumber.extraConfig."53-cardassia-bluetooth" = {
    "wireplumber.settings" = {
      "bluetooth.autoswitch-to-headset-profile" = false;
    };
  };

  # No nix.settings override: on 16 cores / 64 GB the defaults (max-jobs =
  # "auto", cores = 0) already use everything without risking OOM.

  powerManagement.cpuFreqGovernor = lib.mkDefault "powersave";

  # Battery charge thresholds + CPU perf policy (BAT0).
  services.tlp = {
    enable = true;
    settings = {
      CPU_SCALING_GOVERNOR_ON_AC = "performance";
      CPU_SCALING_GOVERNOR_ON_BAT = "powersave";

      CPU_ENERGY_PERF_POLICY_ON_BAT = "power";
      CPU_ENERGY_PERF_POLICY_ON_AC = "performance";

      CPU_MIN_PERF_ON_AC = 0;
      CPU_MAX_PERF_ON_AC = 100;
      CPU_MIN_PERF_ON_BAT = 0;
      CPU_MAX_PERF_ON_BAT = 20;

      START_CHARGE_THRESH_BAT0 = 80;
      STOP_CHARGE_THRESH_BAT0 = 95;

    };
  };

  # TEMP(2026-07-14): fingerprint auth off — the sensor is out of reach when
  # docked at home. Restore this block to re-enable.
  # services.fprintd.enable = true;
  # security.pam.services = {
  #   sudo.fprintAuth = true;
  #   swaylock.fprintAuth = true;
  #   i3lock.fprintAuth = true;
  #   polkit-1.fprintAuth = true;
  # };

  # plugdev: fingerprint reader access (also used by openrazer).
  users.groups.plugdev.members = [ config.users.users.${username}.name ];

  # Mic-mute LED (P14s `platform::micmute`). Detach the kernel `audio-micmute`
  # trigger — it binds the LED to a hardware capture-switch mute, but PipeWire
  # mutes in software and never flips that, so the trigger held the LED dark and
  # overrode manual writes. trigger=none + group-write on `brightness` let the
  # shared mic-mute-toggle keybind drive it. Host-local because this is the only
  # host with this LED node; the script no-ops the LED where it's absent.
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="leds", KERNEL=="platform::micmute", ATTR{trigger}="none", RUN+="${pkgs.coreutils}/bin/chgrp audio /sys/class/leds/platform::micmute/brightness", RUN+="${pkgs.coreutils}/bin/chmod g+w /sys/class/leds/platform::micmute/brightness"
  '';

  # arm64 emulation for cross-arch Docker builds (e.g. the kronor dev-database
  # rebuild, which builds the Postgres image for arm64 as well as amd64).
  # preferStaticEmulators picks the statically-linked qemu with the F (fix-binary)
  # flag so the interpreter is reachable inside a container's mount namespace;
  # without it arm64 containers die with "exec ... no such file or directory".
  boot.binfmt = {
    emulatedSystems = [ "aarch64-linux" ];
    preferStaticEmulators = true;
  };

  environment.systemPackages = [ pkgs.android-studio pkgs.polkit_gnome ];

  programs.nix-ld.enable = true;

  programs.steam.enable = true;

  # DisplayLink/evdi dock support (office dock). Without these patches,
  # unpatched sway/wlroots lights up the dock outputs but flickers windows out
  # to the wallpaper on every damage-heavy update (scrolling, typing) — silent
  # frame corruption, nothing logged. The fix patches wlroots' DRM backend with
  # evdi render-device support (NixOS wiki "DisplayLink").
  #
  # Why the local v3 patch and not the wiki's: the wiki's DisplayLink_v2 patch
  # only accepts literal /dev/dri/card0..9 for WLR_EVDI_RENDER_DEVICE and
  # silently falls back to card0 on anything else. evdi card numbering is
  # dynamic (it can grab card0, bumping the iGPU to card1), so "card0" can mean
  # evdi rendering on itself → EGL device match fails → corrupt software path
  # (flicker-to-wallpaper, cursor trails). v3 accepts any absolute path, so the
  # by-path symlink below works (open() resolves it).
  #
  # scenefx must carry the same patch: it vendors a copy of wlroots' render/
  # egl.c and SwayFX renders through scenefx, so a wlroots-only patch never
  # reaches it (the egl.c:506 error only exists in scenefx's copy).
  #
  # WLR_EVDI_RENDER_DEVICE names the iGPU (Intel Arc, PCI 0000:00:02.0) by-path
  # rather than cardN because evdi numbering shuffles at dock-time; verify once
  # with `ls -l /dev/dri/by-path/` if rendering lands on the wrong device. The
  # overlay targets wlroots_0_20 + scenefx 0.5, what swayfx 0.6 builds on in 26.11.
  nixpkgs.overlays = [
    (final: prev: {
      wlroots_0_20 = prev.wlroots_0_20.overrideAttrs (old: {
        patches = (old.patches or [ ])
          ++ [ ../patches/wlroots-evdi-render-device-v3.patch ];
      });
      scenefx = prev.scenefx.overrideAttrs (old: {
        patches = (old.patches or [ ])
          ++ [ ../patches/scenefx-evdi-render-device-v3.patch ];
      });
    })
  ];
  environment.variables.WLR_EVDI_RENDER_DEVICE =
    "/dev/dri/by-path/pci-0000:00:02.0-card";

  # Fullscreen games (Hades II) froze for 2-5s at a time under 26.11's
  # wlroots 0.20 / scenefx 0.5 while audio kept playing; windowed was fine.
  # Disabling direct scanout fixed it. Retest on the next sway upgrade.
  environment.variables.WLR_SCENE_DISABLE_DIRECT_SCANOUT = "1";
}
