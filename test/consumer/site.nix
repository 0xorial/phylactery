# What hosts/<host>/site.nix used to carry, as plain consumer config.
{ ... }:
{
  services.logind.settings.Login.HandleLidSwitch = "ignore";
}
