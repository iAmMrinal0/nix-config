# bifrost: a small standalone server. No Docker here.
#
# Installed with nixos-anywhere (disko lays out the disk):
#   nix run github:nix-community/nixos-anywhere -- --flake .#bifrost root@<installer-ip>
# Then deployed from the laptop with deploy-rs, never rebuilt on the box:
#   deploy .#bifrost
{ config, pkgs, inputs, hostname, username, ... }:

{
  imports = [
    ../hardware/${hostname}.nix
    ../modules/nixos/system-label.nix
    ../modules/nixos/server-profile.nix
    ../modules/nixos/credproxy
  ];

  modules.server.enable = true;

  # An EFI partition and one ext4 root. No LUKS: the disk is encrypted by
  # the host, and a passphrase at boot would stop it coming back on its own.
  disko.devices.disk.main = {
    type = "disk";
    device = "/dev/vda";
    content = {
      type = "gpt";
      partitions = {
        ESP = {
          priority = 1;
          size = "512M";
          type = "EF00";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
            mountOptions = [ "fmask=0077" "dmask=0077" ];
          };
        };
        root = {
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/";
          };
        };
      };
    };
  };

  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.tmp.cleanOnBoot = true;

  networking.hostName = hostname;
  networking.useDHCP = true;

  time.timeZone = "Europe/Stockholm";

  # 4 GB VM with no disk swap: compressed swap in RAM gives idle sessions
  # somewhere to go. Same settings as yggdrasil.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  boot.kernel.sysctl."vm.swappiness" = 100;

  nix = {
    settings = {
      experimental-features = [ "nix-command" "flakes" ];
      # Not ${username}: a trusted Nix user is root in all but name.
      trusted-users = [ "root" ];
      auto-optimise-store = true;
    };
    gc = {
      automatic = true;
      dates = "daily";
      randomizedDelaySec = "14m";
      options = "--delete-older-than 30d";
    };
  };

  # Reached over the tailnet.
  services.tailscale = {
    enable = true;
    extraSetFlags = [ "--ssh" ];
  };

  # HTTPS on the tailnet for a local web service. Serve config lives in
  # tailscaled's state, so a fresh install would lack it; this re-applies it.
  systemd.services.tailscale-serve-inbox = {
    description = "Tailscale serve: HTTPS for local services";
    after = [ "tailscaled.service" "credproxy.service" ];
    wants = [ "tailscaled.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ts=${config.services.tailscale.package}/bin/tailscale
      # tailscaled may still be connecting at boot.
      for _ in $(seq 1 60); do $ts status >/dev/null 2>&1 && break; sleep 2; done
      $ts serve --bg --https=443 http://127.0.0.1:8765
      # Token page, on a port (so an origin) of its own.
      $ts serve --https=443 --set-path /vault off 2>/dev/null || true
      $ts serve --bg --https=${toString config.services.credproxy.publicPort} unix:${config.services.credproxy.intakeSocket}
    '';
  };
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      # Root only with its dedicated key (deploy-rs, admin); see users.users.root.
      PermitRootLogin = "prohibit-password";
      KbdInteractiveAuthentication = false;
      X11Forwarding = false;
      AllowAgentForwarding = "no";
      AllowTcpForwarding = "no";
      MaxAuthTries = 3;
      LogLevel = "VERBOSE";
      AllowUsers = [ username "root" ];
    };
  };
  # Root's key, for deploy-rs and administration.
  users.users.root.openssh.authorizedKeys.keys = [
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPBgi3WsMN+pRCD1y1hIwv0WMDUwSRaZULAdW/uDOzmW bifrost root"
  ];

  users.users.${username} = {
    isNormalUser = true;
    # No wheel: this user must not reach root.
    # systemd-journal: read system logs without root.
    extraGroups = [ "systemd-journal" ];
    # Start user services at boot, without anyone logging in.
    linger = true;
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIF2VaKwjYmaBmrbVp14QFZBguI9ah8hC+sw91OYH6bg7" # betazed
    ];
  };
  # No sudo at all: root is reached only over sshd with root's own key.
  security.sudo.enable = false;

  environment.systemPackages = with pkgs; [
    git
    rsync
    vim
    jq
    curl
    # Same pinned input as the laptops, so both run the same version.
    inputs.llm-agents.packages.${pkgs.stdenv.hostPlatform.system}.claude-code
    nodejs_24
    sqlite
    python3
    himalaya
    rclone
    gh
    deploy-rs
    sops
    age
    # Some npm packages compile native code on install (e.g. better-sqlite3).
    gcc
    gnumake
    # Headless browser for rendering pages.
    chromium
  ];

  # Fonts so headless pages render text and emoji properly.
  fonts.enableDefaultPackages = true;
  fonts.packages = with pkgs; [ noto-fonts noto-fonts-color-emoji ];

  # Dropped after a week (systemd-tmpfiles-clean runs daily).
  systemd.tmpfiles.rules = [ "e /home/${username}/assistant/shots - - - 7d" ];

  # rclone mounts as the user.
  programs.fuse.userAllowOther = true;

  # --- Secrets (sops) ---
  # One encrypted blob mapping file paths to contents.
  sops = {
    defaultSopsFile = ../sops/bifrost.yaml;
    age.sshKeyPaths = [ "/etc/ssh/ssh_host_ed25519_key" ];
    # Root-only: ${username} must not read it.
    secrets."assistant-files" = {
      mode = "0400";
      restartUnits = [ "assistant-files.service" "credproxy.service" ];
    };
    # Token backup.
    secrets."credproxy-tokens" = {
      mode = "0400";
      restartUnits = [ "credproxy.service" ];
    };
    # Proxy routes.
    secrets."credproxy-routes" = {
      mode = "0400";
      restartUnits = [ "credproxy.service" "assistant-files.service" ];
    };
  };

  # Adds credentials to local requests; see modules/nixos/credproxy.
  services.credproxy = {
    enable = true;
    routesFile = config.sops.secrets."credproxy-routes".path;
    seedFile = config.sops.secrets."assistant-files".path;
    backupFile = config.sops.secrets."credproxy-tokens".path;
  };

  # Restores missing files only; never overwrites. Reads the blob as root,
  # then drops to the user before touching the home directory.
  systemd.services.assistant-files = {
    description = "Restore missing files from sops";
    wantedBy = [ "multi-user.target" ];
    after = [ "credproxy.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      ${pkgs.python3}/bin/python3 - ${config.sops.secrets."assistant-files".path} ${config.sops.secrets."credproxy-routes".path} ${username} <<'EOF'
      import json, os, pwd, sys, tempfile
      files = json.load(open(sys.argv[1]))
      try:
          routes = json.load(open(sys.argv[2]))
      except FileNotFoundError:
          routes = {}
      # "shared" seeds (a file holding other settings too) stay in the home directory.
      held = {t["seed"]["file"].removeprefix("~/").removeprefix(pwd.getpwnam(sys.argv[3]).pw_dir + "/") for t in routes.get("_tokens", {}).values()
              if t.get("seed", {}).get("file") and not t["seed"].get("shared")}
      pw = pwd.getpwnam(sys.argv[3])
      os.setgroups([])
      os.setgid(pw.pw_gid)
      os.setuid(pw.pw_uid)
      home = pw.pw_dir
      kept = skipped = restored = 0
      for rel, content in files.items():
          # Blob keys come as ~/x, x or /home/<user>/x; compare them the same way.
          rel = rel.removeprefix("~/").removeprefix(home + "/")
          if rel in held:
              skipped += 1
              continue
          path = os.path.join(home, rel)
          if os.path.exists(path):
              kept += 1
              continue
          os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
          fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path))
          with os.fdopen(fd, "w") as f:
              f.write(content)
          os.chmod(tmp, 0o600)
          os.replace(tmp, path)
          restored += 1
      print(f"restored {restored} missing files, kept {kept} existing, {skipped} held by the credential proxy")
      EOF
    '';
  };

  programs.git = {
    enable = true;
    config = {
      user = import ../modules/git-identity.nix;
      # GitHub over HTTPS with a fine-grained token (gh's stored login), so
      # the box holds no account-wide SSH key. Remotes copied from the laptop
      # say git@github.com:, so rewrite those too.
      credential."https://github.com".helper = "!gh auth git-credential";
      url."https://github.com/".insteadOf = "git@github.com:";
    };
  };

  # The NAS takes its admin login over plain SSH (no Tailscale SSH there).
  programs.ssh.extraConfig = ''
    Host atlas
      User truenas_admin
  '';

  networking.firewall = {
    enable = true;
    trustedInterfaces = [ "tailscale0" ];
  };

  # A NixOS user service, since this host has no home-manager.
  systemd.user.services.claude-assistant = {
    description = "claude remote-control";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "default.target" ];
    # Don't restart on deploys: it would cut every open session. A new
    # claude-code is picked up on the next start.
    restartIfChanged = false;
    startLimitBurst = 10;
    startLimitIntervalSec = 600;
    environment.PATH = pkgs.lib.mkForce
      "/run/wrappers/bin:/run/current-system/sw/bin:/etc/profiles/per-user/${username}/bin";
    serviceConfig = {
      Type = "simple";
      WorkingDirectory = "/home/${username}/assistant";
      # Remote Control redraws a status screen every second; keep only lines
      # that changed, without escape codes, so it doesn't flood the journal.
      ExecStart = let
        logFilter = pkgs.writeShellScript "claude-assistant-log-filter" ''
          exec ${pkgs.gawk}/bin/awk '
            /\033\[[0-9]+A/ { delete prev; for (k in cur) prev[k] = 1; delete cur }
            {
              line = $0
              gsub(/\033\][^\007]*\007/, "", line)
              gsub(/\033\[[0-9;?]*[A-Za-z]/, "", line)
              if (line ~ /^[[:space:]]*$/) next
              key = line
              gsub(/[0-9.]+s\>/, "", key)
              cur[key] = 1
              if (!(key in prev)) { print line; fflush() }
            }'
        '';
      in "${pkgs.writeShellScript "claude-assistant" ''
        exec claude remote-control --spawn same-dir --name ${hostname}-assistant \
          > >(${logFilter}) 2>&1
      ''}";
      # On a 4 GB VM: throttle sessions before the box runs short, and let the
      # kernel OOM-kill one session rather than the whole server.
      MemoryHigh = "2560M";
      MemoryMax = "3G";
      OOMPolicy = "continue";
      Restart = "always";
      RestartSec = 10;
    };
  };

  # Claude desktop's SSH connections push a generic-Linux Claude CLI to the
  # host, which needs a real /lib64/ld-linux-x86-64.so.2 to start.
  programs.nix-ld.enable = true;

  system.stateVersion = "26.05";
}
