# Per-site settings for the flake's OWN configurations. `{ }` in git on
# purpose: the installer replaces this file in its working copy from the
# config volume's phylactery.conf (bootstrap/config-volume.sh) and saves the
# result to /etc/phylactery/site.nix on the box; scripts/deploy.sh restores it.
# It is imported by flake.nix's siteModule, not by the exported host modules -
# a consumer flake keeps its own site config alongside phylactery.nixosModules.
{ ... }:
{ }
