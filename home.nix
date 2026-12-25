{ inputs, pkgs, lib, config, hostname, username, role, ... }:

{
  imports = [ inputs.home-manager.nixosModules.home-manager ];

  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;
  home-manager.backupFileExtension = "hm-backup";
  home-manager.sharedModules = [ inputs.nix-index-database.homeModules.nix-index ]
    # The namespaced VPN units (kronor.nix) only exist on work hosts.
    ++ lib.optional (role == "work") ./kronor-home.nix;
  home-manager.users.${username} = import ./home/${username}.nix;
  home-manager.extraSpecialArgs = { inherit inputs hostname username role; };

  # At boot, dconf activation runs on a throwaway bus that starts gvfsd. Its
  # FUSE helper can crash as that bus closes, leaving a dead ~/.gvfs mount
  # ("Transport endpoint is not connected" in Thunar).
  systemd.services."home-manager-${username}".environment.GVFS_DISABLE_FUSE = "1";
}
