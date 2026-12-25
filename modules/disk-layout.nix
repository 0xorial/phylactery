# The disko entries of one disk of a host, from hosts/<host>/partitions.json (names, sizes,
# types, ZFS pools) and what goes into each partition. partitions.json is a file of its own because the
# installer reads it too, before anything is evaluated (bootstrap/partitions.py).
#
# A disk of phylactery.disks.beside holds something else that stays (#29). disko must not get such a
# disk: it numbers its partitions 1, 2, 3, and where a number is taken it renames that partition
# and formats it. There the installer makes the partitions, and disko gets each one by its name.
# The mounts are the same both ways, so the installed system does not depend on it.
{ lib, disks, layout }:

# role: disk1 or disk2; contents: { <partition name> = <disko content>; }
role: contents:
let
  partitions = layout.${role};
  names = map (p: p.name) partitions;
  # The installer refuses a machine on which another pool has the name; it goes by partitions.json.
  poolOf = p: contents.${p.name}.content.pool or null;
  wrongPools = lib.filter (p: poolOf p != p.pool or null) partitions;
in
assert lib.assertMsg (lib.naturalSort names == lib.naturalSort (lib.attrNames contents))
  "${role}: partitions.json has ${toString names}, disko.nix has ${toString (lib.attrNames contents)}";
assert lib.assertMsg (wrongPools == [ ])
  "${role}: partitions.json and disko.nix name different pools for ${toString (map (p: p.name) wrongPools)}";
if lib.elem role disks.beside then
  lib.listToAttrs (map (p: lib.nameValuePair "${role}-${p.name}" {
    type = "disk";
    device = "/dev/disk/by-partlabel/${p.label}";
    destroy = false;
    content = contents.${p.name};
  }) partitions)
else {
  ${role} = {
    type = "disk";
    device = "/dev/disk/by-id/${disks.${role}}";
    content = {
      type = "gpt";
      partitions = lib.listToAttrs (map (p: lib.nameValuePair p.name {
        inherit (p) label size type;
        content = contents.${p.name};
      }) partitions);
    };
  };
}
