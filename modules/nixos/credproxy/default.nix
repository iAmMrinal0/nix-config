# Credential-injecting HTTP proxy on loopback, with a one-time page for
# replacing tokens. Local programs call http://127.0.0.1:<port>/<route>/...
# and the proxy adds the route's credentials, so the tokens stay readable only
# by this service's own user. Routes (upstreams, header templates, token
# names) come from a secret file, so the host config names no services.
# See credproxy.py for the routes format.
{ config, lib, pkgs, ... }:
let
  cfg = config.services.credproxy;
  py = "${pkgs.python3}/bin/python3";
  script = ./credproxy.py;
in
{
  options.services.credproxy = {
    enable = lib.mkEnableOption "credential-injecting HTTP proxy";
    routesFile = lib.mkOption {
      type = lib.types.str;
      description = "Path of the routes JSON (a secret).";
    };
    seedFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "JSON of path -> content to import missing tokens from on start.";
    };
    backupFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "JSON of token name -> value (a secret copy of the store) to restore missing tokens from.";
    };
    port = lib.mkOption { type = lib.types.port; default = 8790; };
    intakeSocket = lib.mkOption {
      type = lib.types.str;
      default = "/run/credproxy/intake.sock";
      readOnly = true;
      description = "Unix socket of the token page, for `tailscale serve` (only root can reach it).";
    };
    publicPort = lib.mkOption {
      type = lib.types.port;
      default = 8443;
      description = "HTTPS port the token page is published on. Not shared with another app: pages on one port can read each other.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.credproxy = { isSystemUser = true; group = "credproxy"; };
    users.groups.credproxy = { };

    systemd.services.credproxy = {
      description = "Credential-injecting HTTP proxy";
      wantedBy = [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      restartTriggers = [ script ];
      serviceConfig = {
        User = "credproxy";
        Group = "credproxy";
        StateDirectory = "credproxy";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "credproxy";
        RuntimeDirectoryMode = "0700";
        LoadCredential = [ "routes:${cfg.routesFile}" ]
          ++ lib.optional (cfg.seedFile != null) "seed:${cfg.seedFile}"
          ++ lib.optional (cfg.backupFile != null) "backup:${cfg.backupFile}";
        ExecStartPre = "${py} ${script} seed --routes %d/routes --state /var/lib/credproxy"
          + lib.optionalString (cfg.seedFile != null) " --blob %d/seed"
          + lib.optionalString (cfg.backupFile != null) " --backup %d/backup";
        ExecStart = "${py} ${script} serve --routes %d/routes --state /var/lib/credproxy"
          + " --port ${toString cfg.port} --intake-socket ${cfg.intakeSocket} --public-port ${toString cfg.publicPort}";
        Restart = "on-failure";
        RestartSec = 5;
        UMask = "0077";
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectProc = "invisible";
        RestrictNamespaces = true;
        LockPersonality = true;
        SystemCallArchitectures = "native";
        LimitCORE = 0;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        CapabilityBoundingSet = "";
        SystemCallFilter = [ "@system-service" ];
        MemoryMax = "128M";
      };
    };
  };
}
