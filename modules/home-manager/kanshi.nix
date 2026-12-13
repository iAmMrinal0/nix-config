{ config, lib, pkgs, hostname, ... }:

let
  # `hostname` is always supplied via home-manager.extraSpecialArgs
  # (see home.nix), so we can key the per-host profiles off it directly.
  hostConfig = if builtins.pathExists ./kanshi/${hostname}.nix then
    import ./kanshi/${hostname}.nix { inherit lib pkgs; }
  else {
    profiles = { };
  };

  wallpaperScripts = import ./wallpaper-scripts.nix { inherit pkgs; };

  # Make the laptop panel follow the lid. kanshi matches on connected heads,
  # not the lid, so:
  #   - lid closed: a profile that enables eDP-1 (e.g. `default`, when the
  #     Dell is switched to the other laptop) would light the panel behind a
  #     shut lid, so turn it off.
  #   - lid open: the Dell stays a connected head over USB-C even while its
  #     KVM shows the other laptop, so the lid-closed home profile (eDP off)
  #     still wins and the open laptop sits with a black panel. Switch to the
  #     host's `lidOpenProfile` (panel on, Dell beside it) instead. That
  #     profile enables eDP-1, so its own run of this hook is a no-op — no loop.
  # Run after every profile apply; sway's lid bindswitch (sway/config.nix)
  # covers the lid closing/opening itself.
  lidOpenProfile = hostConfig.lidOpenProfile or null;
  lidSync = pkgs.writeShellScript "kanshi-lid-sync" (''
    if ${pkgs.gnugrep}/bin/grep -qs closed /proc/acpi/button/lid/*/state; then
      ${pkgs.sway}/bin/swaymsg 'output eDP-1 disable' >/dev/null
  '' + lib.optionalString (lidOpenProfile != null) ''
    elif ${pkgs.sway}/bin/swaymsg -t get_outputs -r \
        | ${pkgs.jq}/bin/jq -e 'any(.[]; .name == "eDP-1" and (.active | not))' >/dev/null; then
      ${pkgs.kanshi}/bin/kanshictl switch ${lidOpenProfile}
  '' + ''
    fi
  '');

in {
  services.kanshi = {
    enable = true;
    settings =
      lib.mapAttrsToList (name: profile: {
        profile = profile // {
          inherit name;
          # kanshi applies the profile, then runs exec. Re-power every output
          # so a head that came up DPMS/power-off (hotplugged while the session
          # was idle/locked) actually lights up: kanshi's modeset reports
          # success but never commits a mode to a powered-off CRTC, leaving the
          # panel dark at current_mode 0x0. Idempotent for already-on heads (no
          # modeset, no flicker) and orthogonal to enable/disable, so it won't
          # re-enable an output a profile set to `status disable`. This is the
          # automatic-path counterpart to the same `output * power on` in the
          # rofi-kanshi manual switcher (pkgs/scripts/rofi-kanshi).
          exec = (profile.exec or [ ]) ++ [
            "${pkgs.sway}/bin/swaymsg 'output * power on'"
            # Re-assert the wallpaper on every output. awww keys its per-output
            # cache by connector NAME, but a DP-MST/USB-C dock re-enumerates its
            # monitor under a fresh name on each replug (betazed: DP-2 → DP-3 →
            # DP-4 — the same instability the EDID criteria above exist to dodge).
            # A name awww has never seen has no cache entry to restore, so that
            # head comes up with no wallpaper at all ("failed to read cache file"
            # in awww-daemon's log) and stays bare until wallpaper.timer's next 3h
            # tick.
            #
            # No ordering assumed against the `power on` above — kanshi runs exec
            # commands asynchronously and explicitly does not preserve their order
            # (kanshi(5)), which is also why this needs no `&`. Harmless either
            # way: a DPMS-off head is still an enabled wl_output that awww can
            # paint, and the script's settle wait keys off sway's `.active`, not
            # `.power`.
            #
            # wallpaper-apply, not wallpaper-next: this hook also fires on resume
            # (wakeOutputs' kanshictl reload) and on manual rofi-kanshi switches,
            # and rotating there would reshuffle the wallpaper constantly.
            "${wallpaperScripts.apply}/bin/wallpaper-apply"
            # Repaint waybar after every profile apply. waybar.service starts
            # at sway-session.target alongside kanshi, so at login it can map
            # its bars before kanshi enables the external head; waybar 0.15.0
            # then never puts a bar on that output (betazed 2026-10-21: bar on
            # eDP-1 only, Dell bare, process alive and healthy). A restart
            # re-enumerates outputs and fixes it. try-restart is a no-op when
            # waybar isn't running (e.g. under i3), so it never starts a stray
            # bar on its own.
            "${pkgs.systemd}/bin/systemctl --user try-restart waybar.service"
            "${lidSync}"
          ];
        };
      })
        hostConfig.profiles;
  };

  # Kanshi is managed exclusively by its systemd user unit (see the HM
  # services.kanshi module — Install.WantedBy = sway-session.target,
  # ConditionEnvironment = WAYLAND_DISPLAY, Restart = always).
  #
  # The earlier setup also exec'd kanshi from sway/config.nix to dodge a
  # WAYLAND_DISPLAY-import race on session start, but HM's activation
  # always starts the systemd unit on every nixos-rebuild regardless of
  # WantedBy, so we ended up with two launchers fighting on every
  # rebuild — and the sway-exec'd one was failing silently while the
  # systemd one would briefly enumerate outputs mid-rebuild and latch
  # onto the `default` profile when the Dell hadn't re-enumerated yet
  # (laptop pinned at 0,0, Dell auto-shoved to the right by sway). The
  # fix is to drop the sway-exec line (in sway/config.nix) and back the
  # systemd unit's retry budget so the original race doesn't refail it.
  #
  # Defaults are StartLimitBurst=5 / StartLimitIntervalSec=10s with
  # RestartSec=100ms — five "failed to connect to display" misses in
  # well under a second exhausts the budget. Bumping RestartSec to 2s
  # spreads retries over the full window so the unit can ride out
  # 5–10s of env-propagation lag at session start without hitting the
  # hard limit.
  systemd.user.services.kanshi.Service.RestartSec = lib.mkForce 2;
  systemd.user.services.kanshi.Unit.StartLimitBurst = lib.mkForce 10;
  systemd.user.services.kanshi.Unit.StartLimitIntervalSec = lib.mkForce 30;

  # Restart kanshi when its config changes. The HM module only sets
  # Restart=always (crash respawn), so without this a `nh os switch` that edits
  # a profile wouldn't apply until logout or a manual `systemctl --user restart
  # kanshi`. sd-switch restarts the unit when this trigger's store path changes.
  systemd.user.services.kanshi.Unit.X-Restart-Triggers =
    [ config.xdg.configFile."kanshi/config".source ];
}
