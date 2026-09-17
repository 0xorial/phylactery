# Per-site settings. Empty in git on purpose: the installer replaces this file
# in its working copy from the config volume's phylactery.conf (see
# bootstrap/config-volume.sh), and saves the result to /etc/phylactery/site.nix
# on the installed system. To rebuild from a fresh clone with those settings,
# copy that file back here (it is fine to commit it if it holds no secrets).
{ ... }:
{ }
