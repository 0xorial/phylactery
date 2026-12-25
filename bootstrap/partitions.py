"""phylactery-partitions: what a chosen disk holds, and phylactery's partitions beside it (#29).

The installer asks it before an install and has it make the partitions on a disk that holds
something else. disko never gets such a disk (modules/disk-layout.nix).

    look LAYOUT ROLE DISK     the disk's screen on stderr; on stdout what can be done with it,
                              in the order of the screen's numbers: beside, whole, other.
                              An empty disk has no screen, and only `whole`.
    check LAYOUT PLAN...      stops when the name of a partition or a ZFS pool that the layout needs
                              would exist twice on this machine; else says what the install does
                              to each disk
    make LAYOUT PLAN...       check, and then the partitions on every disk with `beside`
    volumes LAYOUT PLAN...    the partition names of the encrypted volumes
    disks-json PLAN...        disks.json for the flake (flake.nix, siteModule)

LAYOUT is hosts/<host>/partitions.json. ROLE is disk1 or disk2 in it. DISK is a name in
/dev/disk/by-id. PLAN is ROLE:USE:DISK with USE whole or beside.

What nothing here may do is change a partition of somebody else. So:
  - Phylactery's own partitions are those whose partition UUID starts with OWN. Only `make`
    creates such, and only those are replaced. A partition that is merely called "sys" is not
    ours, and with it there the disk gets no install beside it.
  - After the table is written it is read back: every other entry has to be as it was. Else
    this stops before anything is formatted.
"""
import json
import os
import re
import subprocess
import sys
import uuid
from enum import Enum
from pathlib import Path

OWN = "5048594c"     # "PHYL"; the rest of the UUID is random
BY_ID = Path("/dev/disk/by-id")
BY_LABEL = Path("/dev/disk/by-partlabel")
MIB = 1024 * 1024
GIB = 1024 * MIB
REST_MIN = 10 * GIB  # the least that a partition of size 100% gets (/data on terra, /data on luna)
UNITS = {"M": MIB, "G": GIB}
TYPES = {"EF00": "C12A7328-F81F-11D2-BA4B-00A0C93EC93B",   # EFI system partition
         "8300": "0FC63DAF-8483-4772-8E79-3D69D8477DE4"}   # Linux filesystem, as disko makes them


class Failure(Exception):
    """A message for the operator; ends the run with exit 1."""


class Holds(Enum):
    """What a disk holds, for an install in one role."""
    NOTHING = "nothing"            # no partition, no file system
    ROOM = "room"                  # partitions of others, enough free space beside them
    NO_ROOM = "no room"            # partitions of others, too little free space in one piece
    INSTALL = "install"            # partitions that `make` made before; room once they are gone
    NAME_TAKEN = "name taken"      # a partition of others has a name that the layout needs
    POOL_TAKEN = "pool taken"      # a partition of others has a ZFS pool with a name that the layout needs
    OTHER_TABLE = "other table"    # a partition table that is not GPT
    NO_TABLE = "no table"          # data on the disk itself, without a partition table


def call(args, **kw):
    """The finished process, whatever its exit code. In C: `table` reads a message."""
    try:
        return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=300, env={**os.environ, "LC_ALL": "C"}, **kw)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Failure(f"{' '.join(map(str, args))}: {e}") from e


def run(args, **kw):
    r = call(args, **kw)
    if r.returncode:
        raise Failure(f"{' '.join(map(str, args))}: exit {r.returncode}: {(r.stderr or r.stdout).strip()}")
    return r.stdout


def gib(size):
    text = f"{size / GIB:.1f}"
    return text.removesuffix(".0") + " GiB"


def listed(numbers):
    """1, 2 and 5"""
    numbers = [str(n) for n in numbers]
    return " and ".join([", ".join(numbers[:-1]), numbers[-1]] if len(numbers) > 1 else numbers)


# --- reading a disk


def device(disk):
    path = BY_ID / disk
    try:
        return str(path.resolve(strict=True))
    except OSError as e:
        raise Failure(f"no disk {path}: {e}") from e


def signature(node):
    """The file system (TYPE) or partition table (PTTYPE) that blkid finds on a device, probed now and
    not from its cache; None for neither. It exits with 2 both for nothing found and for a device it
    cannot read, so that is tried first. Of a partition it also tells its entry in the disk's table
    (PART_ENTRY_...), and exits with 0 then, whether anything is on the partition or not."""
    try:
        with open(node, "rb") as f:
            f.read(4096)
    except OSError as e:
        raise Failure(f"{node} cannot be read: {e}") from e
    r = call(["blkid", "-p", "-o", "export", node])
    if r.returncode == 2:
        return None
    if r.returncode == 8:   # more than one, blkid does not say which
        return {"TYPE": "more than one file system"}
    if r.returncode:
        raise Failure(f"blkid -p {node}: exit {r.returncode}: {r.stderr.strip()}")
    found = dict(line.split("=", 1) for line in r.stdout.splitlines() if "=" in line)
    return {key: found[key] for key in ("TYPE", "PTTYPE") if key in found} or None


def table(node):
    """The partition table as sfdisk reads it, every entry with its number; None without one."""
    r = call(["sfdisk", "--json", node])
    if r.returncode:
        if "does not contain a recognized partition table" in r.stderr:
            return None
        raise Failure(f"sfdisk --json {node}: exit {r.returncode}: {r.stderr.strip()}")
    t = json.loads(r.stdout)["partitiontable"]
    for p in t.setdefault("partitions", []):
        p["number"] = int(re.fullmatch(r"p?(\d+)", p["node"][len(node):])[1])
    return t


def is_own(p):
    return p.get("uuid", "").lower().startswith(OWN)


def device_tree(columns, *nodes):
    """lsblk's devices, each with what is on top of it in `children`. NAME is what makes it a tree:
    without that column lsblk gives a flat list, and a volume does not show whose partition it is on."""
    return json.loads(run(["lsblk", "-J", "-o", f"NAME,{columns}", *nodes]))["blockdevices"]


def filesystems(node):
    """{partition: file system}, for the screen only."""
    return {d["path"]: d["fstype"] for d in json.loads(run(["lsblk", "-J", "-l", "-o", "PATH,FSTYPE", node]))["blockdevices"]}


def disk_size(node):
    return int(run(["lsblk", "-b", "-d", "-n", "-o", "SIZE", node]))


def all_partitions():
    """Every partition of the machine: its device, its disk's, its name, whether it is ours."""
    found = json.loads(run(["lsblk", "-J", "-l", "-o", "PATH,TYPE,PKNAME,PARTLABEL,PARTUUID"]))["blockdevices"]
    return [(d["path"], f"/dev/{d['pkname']}", d["partlabel"], is_own({"uuid": d["partuuid"] or ""})) for d in found if d["type"] == "part"]


def all_pools():
    """Every device with a ZFS pool on it: the device, its disk's, the pool's name, whether it is on a
    partition of ours. A pool in a volume that is not open does not show, and disko cannot see it either."""
    found = []

    def walk(d, disk, own):
        own = own or is_own({"uuid": d["partuuid"] or ""})
        if d["fstype"] == "zfs_member":
            found.append((d["path"], disk, d["label"], own))
        for child in d.get("children", []):
            walk(child, disk, own)

    for d in device_tree("PATH,FSTYPE,LABEL,PARTUUID"):
        walk(d, d["path"], False)
    return found


# --- the free space


def room(t, others, wanted):
    """Where the partitions of `wanted` go beside `others`: (entries, or None when they do not fit;
    the largest free block; all free space; what they need at least). In bytes, but for the entries."""
    sector = t["sectorsize"]
    grain = MIB // sector
    blocks, at = [], t["firstlba"]
    for start, size in sorted((p["start"], p["size"]) for p in others) + [(t["lastlba"] + 1, 0)]:
        first, end = -(-at // grain) * grain, start // grain * grain
        if end > first:
            blocks.append((end - first, first))
        at = max(at, start + size)
    largest, first = max(blocks, default=(0, 0))
    fixed = [None if p["size"] == "100%" else int(p["size"][:-1]) * UNITS[p["size"][-1]] for p in wanted]
    needed = sum(REST_MIN if size is None else size for size in fixed)
    free = sum(size for size, _ in blocks) * sector
    if largest * sector < needed:
        return None, largest * sector, free, needed
    rest = largest - sum(size // sector for size in fixed if size is not None)
    entries = []
    for p, size in zip(wanted, fixed):
        sectors = rest if size is None else size // sector
        entries.append({"start": first, "size": sectors, "type": TYPES[p["type"]], "name": p["label"], "bytes": sectors * sector,
                        "uuid": f"{OWN}{str(uuid.uuid4())[8:]}".upper()})
        first += sectors
    return entries, largest * sector, free, needed


def foreign_pools(node, wanted):
    return [(path, name) for path, disk, name, own in all_pools() if disk == node and not own and name in [w.get("pool") for w in wanted]]


def survey(node, wanted):
    """What the disk holds: (Holds, its table, the partitions of others, ours, what room() says)."""
    t = table(node)
    found = signature(node)
    if t is None:
        return (Holds.NO_TABLE if found else Holds.NOTHING), found, [], [], None
    own = [p for p in t["partitions"] if is_own(p)]
    others = [p for p in t["partitions"] if not is_own(p)]
    if not t["partitions"]:
        return (Holds.NO_TABLE, found, [], [], None) if found and "TYPE" in found else (Holds.NOTHING, t, [], [], None)
    if t["label"] != "gpt":
        return Holds.OTHER_TABLE, t, others, own, None
    fit = room(t, others, wanted)
    if any(p.get("name") in [w["label"] for w in wanted] for p in others):
        return Holds.NAME_TAKEN, t, others, own, fit
    if foreign_pools(node, wanted):
        return Holds.POOL_TAKEN, t, others, own, fit
    if fit[0] is None:
        return Holds.NO_ROOM, t, others, own, fit
    return (Holds.INSTALL if own else Holds.ROOM), t, others, own, fit


# --- the commands


def new_partitions(entries):
    return ", ".join(f"{'boot' if e['type'] == TYPES['EF00'] else e['name']} {gib(e['bytes'])}" for e in entries)


def look(layout, role, disk):
    node, wanted = device(disk), layout[role]
    holds, t, others, own, fit = survey(node, wanted)
    if holds is Holds.NOTHING:
        return ["whole"]
    out = lambda text="": print(text, file=sys.stderr)
    out()
    out(f"{disk} ({gib(disk_size(node))}) is not empty:")
    if holds is Holds.NO_TABLE:
        out(f"  {t.get('TYPE') or t.get('PTTYPE', 'data') + ' partition table'}, on the disk itself")
    else:
        types = filesystems(node)
        rows = [(str(p["number"]), p.get("name") or "(no name)", types.get(p["node"]) or "unknown content", gib(p["size"] * t["sectorsize"]),
                 "phylactery, from an earlier install" if is_own(p) else "") for p in sorted(own + others, key=lambda p: p["number"])]
        widths = [max(len(row[i]) for row in rows) for i in range(4)]
        for row in rows:
            out(("  " + "  ".join(cell.ljust(width) for cell, width in zip(row, widths)) + "  " + row[4]).rstrip())
    if fit:
        entries, largest, free, needed = fit
        gone = f" once {listed(p['number'] for p in own)} {'is' if len(own) == 1 else 'are'} gone" if own else ""
        out(f"  free{gone}: {gib(free)}" + ("" if largest == free else f", the largest block {gib(largest)}"))
    out()
    stays = listed(sorted(p["number"] for p in others))
    beside = []
    match holds:
        case Holds.ROOM:
            beside = [f"Install in the free space. Not touched: {stays}.", f"New: {new_partitions(entries)}"]
        case Holds.INSTALL:
            beside = [f"Replace phylactery's {listed(sorted(p['number'] for p in own))}. What is in {'it' if len(own) == 1 else 'them'} is erased."
                      + (f" Not touched: {stays}." if others else ""), f"New: {new_partitions(entries)}"]
        case Holds.NO_ROOM:
            out(f"No install beside them: that needs {gib(needed)} free in one block.")
        case Holds.NAME_TAKEN:
            taken = [p for p in others if p.get("name") in [w["label"] for w in wanted]]
            out("No install beside them: phylactery needs the partition name " + " and ".join(f"{p['name']} (now {p['number']})" for p in taken)
                + " for itself. Renamed, it can stay.")
        case Holds.POOL_TAKEN:
            out("No install beside them: phylactery makes a ZFS pool named " + " and ".join(f"{name}, and {path} has one" for path, name in foreign_pools(node, wanted))
                + ". Imported under another name and exported, it can stay.")
        case Holds.OTHER_TABLE:
            out(f"No install beside them: the partition table is {'MBR' if t['label'] == 'dos' else t['label']}, and only GPT will do.")
        case Holds.NO_TABLE:
            out("No install beside it: the disk has no partition table to add to.")
    uses = [("beside", beside)] if beside else []
    uses += [("whole", ["Erase the whole disk, with everything on it"]), ("other", ["Choose another disk"])]
    for n, (_, lines) in enumerate(uses, 1):
        out(f"  {n}) {lines[0]}")
        for line in lines[1:]:
            out(f"     {line}")
    out()
    return [use for use, _ in uses]


def check(layout, plan):
    """Every device of the layout is found by its partition name, so no other partition of this
    machine may have one: /dev/disk/by-partlabel has room for one of the two. The same for the
    pools: disko runs `zpool import -f <name>` first, and where that finds one of somebody else it
    makes no pool and puts its datasets into that one."""
    use_of = {device(disk): use for _, use, disk in plan}
    needed = {w["label"] for role, _, _ in plan for w in layout[role]}
    pools = {w["pool"] for role, _, _ in plan for w in layout[role] if "pool" in w}
    taken = []
    for what, names, found in (("partition", needed, all_partitions()), ("ZFS pool", pools, all_pools())):
        for path, disk, name, own in found:
            gone = use_of.get(disk) == "whole" or use_of.get(disk) == "beside" and own
            if name in names and not gone:
                taken.append(f"    {what} {name}: {path}" + (" (phylactery's, from an earlier install)" if own else ""))
    if taken:
        raise Failure("The install needs these names, and what stays on this machine has them:\n" + "\n".join(taken) +
                      "\n    Unplug that disk, rename the partition or the pool, or have the disk erased. Nothing was changed.")
    print("What the install does:")
    for role, use, disk in plan:
        if use == "whole":
            print(f"  {disk}: ERASED, all data on it")
            continue
        holds, _, others, own, fit = survey(device(disk), layout[role])
        if holds not in (Holds.ROOM, Holds.INSTALL):
            raise Failure(f"{disk} has no room for an install beside its partitions ({holds.value}). Nothing was changed.")
        print(f"  {disk}: new partitions {new_partitions(fit[0])}")
        if own:
            print(f"    erased: phylactery's {listed(sorted(p['number'] for p in own))}")
        if others:
            print(f"    not touched: {', '.join(str(p['number']) + ' ' + (p.get('name') or '(no name)') for p in sorted(others, key=lambda p: p['number']))}")


def release(nodes):
    """Lets go of what an earlier run of the installer, or the console's Unlock, has open on our
    partitions. A failure stops the install: whatever still uses them would write over the new ones."""
    pools, mounts, volumes = [], [], []

    def walk(d):
        for child in d.get("children", []):
            walk(child)
        mounts.extend(m for m in d["mountpoints"] if m)
        if d["fstype"] == "zfs_member" and d["label"] and d["label"] not in pools:
            pools.append(d["label"])
        if d["type"] == "crypt":
            volumes.append(d["path"])

    for d in device_tree("PATH,TYPE,FSTYPE,LABEL,MOUNTPOINTS", *nodes):
        walk(d)
    if pools:
        imported = run(["zpool", "list", "-H", "-o", "name"]).split()
        for pool in pools:
            if pool in imported:
                run(["zpool", "export", pool])
    for mount in sorted(mounts, key=len):   # /mnt takes /mnt/boot with it
        if os.path.ismount(mount):
            run(["umount", "-R", mount])
    for volume in volumes:
        run(["cryptsetup", "close", volume])


def settle():
    run(["udevadm", "settle", "--timeout=60"])


def blank(node):
    """disko leaves a partition alone that already has a LUKS header or a file system, and the
    space may hold one of an earlier install, at the same place."""
    with open(node, "r+b") as f:
        size = f.seek(0, os.SEEK_END)
        for start in (0, max(0, size - 32 * MIB)):
            f.seek(start)
            f.write(bytes(min(32 * MIB, size - start)))
        f.flush()
        os.fsync(f.fileno())
    found = signature(node)
    if found:
        raise Failure(f"{node} was overwritten at both ends and still shows {found}. Nothing was formatted.")


def make_beside(layout, role, disk):
    node = device(disk)
    holds, before, others, own, fit = survey(node, layout[role])
    if holds not in (Holds.ROOM, Holds.INSTALL):
        raise Failure(f"{disk} has no room for an install beside its partitions ({holds.value}). Nothing was changed on it.")
    entries = fit[0]
    if own:
        release([p["node"] for p in own])
        # Without --no-reread sfdisk refuses a disk of which anything is mounted or open.
        run(["sfdisk", "--delete", node, *(p["number"] for p in own)])
    script = "".join(f'start={e["start"]}, size={e["size"]}, type={e["type"]}, uuid={e["uuid"]}, name="{e["name"]}"\n' for e in entries)
    run(["sfdisk", "--append", "--wipe", "never", "--wipe-partitions", "never", node], input=script)
    settle()
    after = table(node)
    entry = lambda p: {key: p.get(key) for key in ("number", "start", "size", "type", "uuid", "name", "attrs")}
    was, now = [entry(p) for p in others], [entry(p) for p in after["partitions"] if not is_own(p)]
    if (was, before["id"]) != (now, after["id"]):
        raise Failure(f"THE PARTITION TABLE OF {disk} IS NOT AS IT WAS. Nothing was formatted.\n    before: {was}\n    now:    {now}")
    made = [p for p in after["partitions"] if is_own(p)]
    key = lambda p: (p["start"], p["size"], p["uuid"], p["name"])
    if sorted(map(key, made)) != sorted(map(key, entries)):
        raise Failure(f"The new partitions of {disk} are not the ones asked for. Nothing was formatted.\n    asked: {entries}\n    made:  {made}")
    for p in made:
        blank(p["node"])
    settle()
    for p in made:
        link = BY_LABEL / p["name"]
        if str(link.resolve()) != p["node"]:
            raise Failure(f"{link} leads to {link.resolve()}, not to the new {p['node']}. Nothing was formatted.")
        print(f"  made {p['node']}: {p['name']}, {gib(p['size'] * after['sectorsize'])}")


def disks_json(plan):
    d = {role: disk for role, _, disk in plan}
    beside = [role for role, use, _ in plan if use == "beside"]
    return json.dumps({**d, **({"beside": beside} if beside else {})}, indent=2)


def plans(args):
    plan = [tuple(a.split(":", 2)) for a in args]   # a by-id name can have colons
    for p in plan:
        if len(p) != 3 or p[0] not in ("disk1", "disk2") or p[1] not in ("whole", "beside") or not p[2]:
            raise Failure(f"not a ROLE:USE:DISK: {':'.join(p)}")
    if not plan:
        raise Failure("no ROLE:USE:DISK given")
    return plan


def load(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError) as e:
        raise Failure(f"layout {path}: {e}") from e


def main(args):
    match args:
        case ["look", layout, role, disk]:
            print(" ".join(look(load(layout), role, disk)))
        case ["check", layout, *plan]:
            check(load(layout), plans(plan))
        case ["make", layout, *plan]:
            layout, plan = load(layout), plans(plan)
            check(layout, plan)
            for role, use, disk in plan:
                if use == "beside":
                    make_beside(layout, role, disk)
        case ["volumes", layout, *plan]:
            layout = load(layout)
            print(" ".join(w["label"] for role, _, _ in plans(plan) for w in layout[role] if w["type"] != "EF00"))
        case ["disks-json", *plan]:
            print(disks_json(plans(plan)))
        case _:
            print(__doc__, file=sys.stderr)
            return 2
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Failure as e:
        print(f"==> {e}", file=sys.stderr)
        sys.exit(1)
