{
  description = "NixOS configurations for my machines";

  # Bootstrap caches: cache.nix only applies on an installed system, so a
  # fresh `nixos-install` from the ISO wouldn't know about these. Carrying
  # them in the flake lets the installer use them after the
  # "accept flake config?" prompt (or --accept-flake-config). Only the
  # bootstrap subset — see cache-list.nix for why not the full set.
  # Literals required: the flake parser rejects computed nixConfig values
  # ("setting is a thunk"), so this cannot import cache-list.nix — keep
  # the two in sync by hand.
  nixConfig = {
    extra-substituters = [
      "https://iammrinal0.cachix.org"
      "https://nix-community.cachix.org"
    ];
    extra-trusted-public-keys = [
      "iammrinal0.cachix.org-1:uWCwkRYptDrFnr4qxYyYFJZb4+e/QebcODAe8Of/ngc="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };

  inputs = {
    nixpkgs = { url = "github:NixOS/nixpkgs/nixos-26.11"; };
    nixpkgs-unstable = { url = "github:NixOS/nixpkgs/nixos-unstable"; };
    nur = { url = "github:nix-community/NUR"; };
    home-manager = {
      url = "github:nix-community/home-manager/release-26.11";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    emacs-overlay = {
      url = "github:nix-community/emacs-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-hardware = { url = "github:NixOS/nixos-hardware/master"; };
    deploy-rs = {
      url = "github:serokell/deploy-rs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Declarative Flatpak management: lets us pin remotes and apps in
    # nix and reconcile installed state on rebuild. Used by
    # modules/nixos/gfn.nix to install com.nvidia.geforcenow + its
    # required org.freedesktop.Platform//24.08 runtime. No
    # `nixpkgs.follows` — nix-flatpak doesn't import nixpkgs heavily
    # and pinning it doesn't gain us anything.
    nix-flatpak = { url = "github:gmodena/nix-flatpak/?ref=latest"; };
    emacsConfiguration = {
      url = "github:iammrinal0/.emacs.d";
      # No nixpkgs.follows — the emacs env is prebuilt against .emacs.d's
      # own locked nixpkgs/emacs-overlay and pushed to iammrinal0.cachix.org;
      # following our nixpkgs would change the drv hashes and native-compile
      # everything locally instead of substituting (same reasoning as
      # llm-agents). This also means `nix flake update` here never rebuilds
      # emacs — only bumping this input (after a push of .emacs.d) does.
    };
    zsh-autosuggestions = {
      url = "github:zsh-users/zsh-autosuggestions";
      flake = false;
    };
    zsh-nix-shell = {
      url = "github:chisui/zsh-nix-shell";
      flake = false;
    };
    nix4vscode = {
      url = "github:nix-community/nix4vscode";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
    haskell-yesod-quasiquotes = {
      url = "github:kronor-io/haskell-yesod-quasiquotes";
      flake = false;
    };
    llm-agents = {
      url = "github:numtide/llm-agents.nix";
      # Intentionally not following our nixpkgs — numtide pre-builds against
      # its own pinned nixpkgs and pushes those exact paths to cache.numtide.com.
      # Following our nixpkgs would change the drv hashes and miss that cache,
      # native-compiling everything locally; the pin also keeps packages like
      # `apm` on the nixpkgs revision they're actually built and tested against.
    };
  };

  outputs = inputs@{ self, nixpkgs, nur, home-manager, sops-nix, disko
    , emacs-overlay, nixos-hardware, emacsConfiguration, zsh-autosuggestions
    , zsh-nix-shell, haskell-yesod-quasiquotes, nixpkgs-unstable, nix4vscode
    , llm-agents, nix-index-database, nix-flatpak, deploy-rs }:
    let
      username = "iammrinal0";
      deployPkgs = import nixpkgs {
        system = "x86_64-linux";
        overlays = [
          deploy-rs.overlays.default
          (final: prev: {
            deploy-rs = {
              inherit (nixpkgs.legacyPackages.x86_64-linux) deploy-rs;
              lib = prev.deploy-rs.lib;
            };
          })
        ];
      };
      server = name: {
        # LAN sshd, not Tailscale SSH: a switch that restarts tailscaled would
        # cut its own session halfway. Addresses are in ssh-config-private.
        hostname = "${name}-lan";
        # Never reuse a multiplexed connection from ~/.ssh/config: magic
        # rollback's confirmation must prove a fresh SSH session works.
        sshOpts = [ "-o" "ControlMaster=no" "-o" "ControlPath=none" ];
        profiles.system = {
          sshUser = username;
          user = "root";
          path = deployPkgs.deploy-rs.lib.activate.nixos
            self.nixosConfigurations.${name};
        };
      };
    in {
      # Servers only; the laptops still switch themselves with nixos-rebuild.
      # Deploy with `deploy .#yggdrasil` / `deploy .#dvalinn` / `deploy .#bifrost`. Builds here,
      # copies over, switches, then reconnects over a fresh SSH session; if
      # that fails within confirmTimeout the host rolls itself back. 90s
      # rather than the default 30 leaves room for tailscaled restarting.
      deploy = {
        confirmTimeout = 90;
        nodes = {
          yggdrasil = server "yggdrasil";
          dvalinn = server "dvalinn";
          # Deploys log in as root with a dedicated key: ssh-add it first.
          bifrost = nixpkgs.lib.recursiveUpdate (server "bifrost") {
            sshOpts = [ "-o" "ControlMaster=no" "-o" "ControlPath=none"
                        "-o" "IdentitiesOnly=yes" "-i" "~/.ssh/bifrost/bifrost_root" ];
            profiles.system.sshUser = "root";
          };
        };
      };

      checks.x86_64-linux =
        deployPkgs.deploy-rs.lib.deployChecks self.deploy;

      # `role` (home | work | server) gates purpose-flavored config —
      # torrenting on home hosts, kronor on work hosts — while hardware
      # traits stay per-host (modules/home/host-specific.nix). The shared
      # desktop overlay stack lives in base.nix, which both laptops import
      # via their hosts/*.nix.
      nixosConfigurations = {
        betazed = let hostname = "betazed";
        in nixpkgs.lib.nixosSystem {
          specialArgs = {
            inherit inputs hostname username;
            role = "home";
          };
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/${hostname}.nix
            ./cache.nix
            ./modules/nixos/host-guard.nix
            sops-nix.nixosModules.sops
          ];
        };
        cardassia = let hostname = "cardassia";
        in nixpkgs.lib.nixosSystem {
          specialArgs = {
            inherit inputs hostname username;
            role = "work";
          };
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/${hostname}.nix
            ./cache.nix
            ./modules/nixos/host-guard.nix
            ./kronor.nix
            sops-nix.nixosModules.sops
            # disko owns cardassia's partitioning (modules/nixos/disk-layout.nix).
            # Only this host enables it, so betazed evaluate unchanged.
            disko.nixosModules.disko
          ];
        };
        yggdrasil = let hostname = "yggdrasil";
        in nixpkgs.lib.nixosSystem {
          specialArgs = {
            inherit inputs hostname username;
            role = "server";
          };
          # Lean headless server: no desktop overlays. sops-nix is included
          # (the backup job pulls its borg passphrase + rclone creds from
          # sops), but it still doesn't share the base.nix the desktop hosts
          # use. See hosts/yggdrasil.nix.
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/${hostname}.nix
            ./cache.nix
            ./modules/nixos/host-guard.nix
            sops-nix.nixosModules.sops
          ];
        };
        bifrost = let hostname = "bifrost";
        in nixpkgs.lib.nixosSystem {
          specialArgs = {
            inherit inputs hostname username;
            role = "server";
          };
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/${hostname}.nix
            ./cache.nix
            ./modules/nixos/host-guard.nix
            sops-nix.nixosModules.sops
            disko.nixosModules.disko
          ];
        };
        dvalinn = let hostname = "dvalinn";
        in nixpkgs.lib.nixosSystem {
          specialArgs = {
            inherit inputs hostname username;
            role = "server";
          };
          modules = [
            { nixpkgs.hostPlatform = "x86_64-linux"; }
            ./hosts/${hostname}.nix
            ./cache.nix
            ./modules/nixos/host-guard.nix
            sops-nix.nixosModules.sops
            disko.nixosModules.disko
          ];
        };
      };
    };
}
