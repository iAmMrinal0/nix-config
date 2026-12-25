# Refuse to switch a machine to another host's configuration.
#
# `nixos-rebuild switch --flake .#yggdrasil --target-host dvalinn` would
# otherwise happily activate yggdrasil's filesystems, bootloader and services
# on dvalinn. The check runs on the target, before activation, and compares
# the hostname of the system already installed there (/etc/hostname, written
# by the generation that is live now) with the one the incoming configuration
# was built for.
#
# No /etc/hostname means nothing is installed yet - a first install from the
# nixos-anywhere / nixos-install chroot, whose kernel still says "nixos" -
# so the check stands aside. New hosts need nothing beyond importing this.
#
# Renaming a host on purpose: `sudo touch /run/nixos-allow-host-change` on it
# first. /run is tmpfs, so the permission is gone after the next reboot.
{ config, pkgs, ... }:

let
  expected = config.networking.hostName;
in
{
  system.preSwitchChecks.hostGuard = ''
    [ -s /etc/hostname ] || exit 0
    running="$(${pkgs.coreutils}/bin/tr -d '[:space:]' < /etc/hostname)"
    if [ "$running" != ${pkgs.lib.escapeShellArg expected} ] \
       && [ ! -e /run/nixos-allow-host-change ]; then
      echo "host-guard: this machine is '$running', but the configuration is for '${expected}'." >&2
      echo "host-guard: refusing to switch. If this is a deliberate rename, run" >&2
      echo "host-guard:   sudo touch /run/nixos-allow-host-change" >&2
      echo "host-guard: on '$running' and try again." >&2
      exit 1
    fi
  '';
}
