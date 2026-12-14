{ config, lib, pkgs, ... }:

with lib;

# Lid closed only turns the panel off (sway/kanshi); this decides sleep:
# suspend once the lid has been shut with no charger for 5 minutes in a
# row, docked or not. logind can only act the instant the lid closes, and a
# monitor blip that drops USB-C power and display together made it suspend
# docked laptops, so it ignores the lid and this polls instead. Polling
# also covers unplugging with the lid already shut.

let
  cfg = config.modules.lidSuspend;

  lidSuspend = pkgs.writeShellApplication {
    name = "lid-suspend";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.systemd ];
    text = ''
      # ACPI Mains rather than battery status: a dock too weak for the load
      # still reads Discharging, and TLP's charge limit reads Not charging.
      powered() {
        local s
        for s in /sys/class/power_supply/*; do
          [ "$(cat "$s/type" 2>/dev/null)" = Mains ] || continue
          [ "$(cat "$s/online" 2>/dev/null)" = 1 ] && return 0
        done
        return 1
      }

      # CLOCK_BOOTTIME: keeps counting through suspend, so a wake shows as a
      # jump, and NTP can't step it.
      uptime() { local u _; read -r u _ < /proc/uptime; echo "''${u%.*}"; }

      since=""
      last=$(uptime)
      while :; do
        now=$(uptime)
        if grep -qs closed /proc/acpi/button/lid/*/state && ! powered; then
          if [ $((now - last)) -gt 60 ]; then
            # Just woke with the lid still shut, e.g. a stray wake in a bag:
            # go back to sleep after 30 s, like logind's holdoff.
            since=$((now - ${toString (cfg.delay - 30)}))
          elif [ -z "$since" ]; then
            since=$now
          fi
          if [ $((now - since)) -ge ${toString cfg.delay} ]; then
            # Root, so an app's sleep inhibitor can't make this fail and
            # leave the laptop awake, matching logind's lid handling.
            systemctl suspend --check-inhibitors=no || true
            # Retry no sooner than 30 s if it didn't take.
            since=$((now - ${toString (cfg.delay - 30)}))
          fi
        else
          since=""
        fi
        last=$now
        sleep 10
      done
    '';
  };
in {
  options.modules.lidSuspend = {
    enable = mkEnableOption
      "suspend after the lid has been closed without a charger for a while";

    delay = mkOption {
      type = types.ints.between 60 3600;
      default = 300;
      description = "Seconds of lid closed with no charger before suspend.";
    };
  };

  config = mkIf cfg.enable {
    services.logind.settings.Login = {
      HandleLidSwitch = "ignore";
      HandleLidSwitchExternalPower = "ignore";
      HandleLidSwitchDocked = "ignore";
    };

    systemd.services.lid-suspend = {
      description = "Suspend after the lid is closed without a charger";
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        ExecStart = getExe lidSuspend;
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
