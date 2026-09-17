#!/usr/bin/env python3
"""Mirror an MBR partition of a stick image into its GPT.

The installer ISO is an xorriso hybrid: a GPT that is valid (macOS uses it) and
an MBR with no 0xEE protective entry (so the Linux kernel ignores the GPT and
uses the MBR). make-stick.sh appends the config partition as MBR entry 3, which
the kernel sees - but macOS, reading only the GPT, does not. This adds the same
extent to the GPT so both agree.

The GPT's usable range ends at the ISO, and its backup header sits at the ISO's
last sector, so the image is grown by 1 MiB and the backup header + entry array
rebuilt at the new end, with last_usable_lba raised to cover the partition.
The MBR is left untouched.

    gpt-add-partition.py IMAGE MBR_ENTRY_NUMBER [NAME]
"""
import struct
import sys
import uuid
import zlib

BASIC_DATA = uuid.UUID("EBD0A0A2-B9E5-4433-87C0-68B6B72699C7")  # FAT/NTFS/exFAT
SECTOR = 512
MIB = 1024 * 1024


def crc(b):
    return zlib.crc32(bytes(b)) & 0xFFFFFFFF


def main(path, entry_no, name):
    with open(path, "r+b") as f:
        mbr = f.read(SECTOR)
        if mbr[510:512] != b"\x55\xaa":
            sys.exit("no MBR signature")
        rec = mbr[446 + 16 * (entry_no - 1):446 + 16 * entry_no]
        ptype = rec[4]
        start, count = struct.unpack_from("<II", rec, 8)
        if count == 0:
            sys.exit(f"MBR entry {entry_no} is empty")
        end = start + count - 1

        f.seek(SECTOR)
        hdr = bytearray(f.read(92))
        if hdr[:8] != b"EFI PART":
            sys.exit("no GPT header at LBA 1")
        (hsz,) = struct.unpack_from("<I", hdr, 12)
        if hsz != 92:
            sys.exit(f"unexpected GPT header size {hsz}")
        entries_lba, n, esz = struct.unpack_from("<QII", hdr, 72)
        f.seek(entries_lba * SECTOR)
        ents = bytearray(f.read(n * esz))

        for i in range(n):
            e = ents[i * esz:(i + 1) * esz]
            if e[:16] == b"\0" * 16:
                slot = i
                break
            s, l = struct.unpack_from("<QQ", e, 32)
            if s <= end and start <= l:
                sys.exit(f"GPT entry {i + 1} ({s}-{l}) overlaps {start}-{end}")
        else:
            sys.exit("no free GPT entry")

        ent = bytearray(esz)
        ent[0:16] = BASIC_DATA.bytes_le
        ent[16:32] = uuid.uuid4().bytes_le
        struct.pack_into("<QQQ", ent, 32, start, end, 0)
        ent[56:56 + 2 * len(name)] = name.encode("utf-16le")
        ents[slot * esz:(slot + 1) * esz] = ent

        # Grow by a whole MiB and put the backup GPT at the new end.
        size = f.seek(0, 2)
        new_size = (size + MIB + MIB - 1) // MIB * MIB
        f.truncate(new_size)
        total = new_size // SECTOR
        esects = (n * esz + SECTOR - 1) // SECTOR
        bak_hdr = total - 1
        bak_ents = bak_hdr - esects
        last_usable = bak_ents - 1
        if last_usable < end:
            sys.exit("image too small for backup GPT after the partition")
        ecrc = crc(ents)

        def header(cur, bak, elba):
            h = bytearray(hdr)
            struct.pack_into("<Q", h, 24, cur)
            struct.pack_into("<Q", h, 32, bak)
            struct.pack_into("<Q", h, 48, last_usable)
            struct.pack_into("<Q", h, 72, elba)
            struct.pack_into("<I", h, 88, ecrc)
            struct.pack_into("<I", h, 16, 0)
            struct.pack_into("<I", h, 16, crc(h))
            return bytes(h) + b"\0" * (SECTOR - len(h))

        f.seek(SECTOR)
        f.write(header(1, bak_hdr, entries_lba))
        f.seek(entries_lba * SECTOR)
        f.write(bytes(ents))
        f.seek(bak_ents * SECTOR)
        f.write(bytes(ents) + b"\0" * (esects * SECTOR - n * esz))
        f.seek(bak_hdr * SECTOR)
        f.write(header(bak_hdr, 1, bak_ents))

    print(f"gpt[{slot + 1}] {name}: {start}-{end} (MBR type 0x{ptype:02x}); "
          f"image {total} sectors, backup GPT at {bak_hdr}")


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    main(sys.argv[1], int(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else "PHYLACTERY")
