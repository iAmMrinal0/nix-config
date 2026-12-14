{ writeShellApplication, pulseaudio }:

# Mirrors the default source's mute onto the webcam. The camera advertises a
# HID telephony Mute LED (output report 8, bit 0); setting it switches off the
# yellow mic-in-use light, so the light reads "mic live". Watching pactl events
# instead of hooking mic-mute-toggle also catches mutes from pavucontrol and
# default source changes. udev starts this when /dev/mx-brio-hid appears and
# stops it on unplug (base.nix), so a re-plug, which clears the bit, gets a
# fresh write.
writeShellApplication {
  name = "brio-mute-led";
  runtimeInputs = [ pulseaudio ];
  text = ''
    dev=/dev/mx-brio-hid
    last=""

    # Writes only on change: source 'change' events fire on every volume
    # tweak. "force" rewrites anyway, for a new card or source.
    apply() {
      [ -w "$dev" ] || return 0
      local state bit
      state=$(pactl get-source-mute @DEFAULT_SOURCE@ 2>/dev/null) || return 0
      if [[ $state == *yes* ]]; then bit=1; else bit=0; fi
      [ "''${1:-}" = force ] || [ "$bit" != "$last" ] || return 0
      if [ "$bit" = 1 ]; then
        printf '\x08\x01' > "$dev" 2>/dev/null || return 0
      else
        printf '\x08\x00' > "$dev" 2>/dev/null || return 0
      fi
      last=$bit
    }

    apply force
    pactl subscribe | while read -r line; do
      case "$line" in
        *" on card #"* | *"'new' on source #"*) apply force ;;
        *" on source #"* | *" on server"*) apply ;;
      esac
    done
  '';
}
