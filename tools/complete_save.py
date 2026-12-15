#!/usr/bin/env python3
"""The complete save (OpenSmash.Core/CompleteSave.cs's CompleteIn), for a system_data.bin on its own: the same bits
set, at the same offsets, with the same checks - for a save that no launcher starts the game from (the iOS port: the
save is copied to the phone, completed here first).

Usage:
  complete_save.py <system_data.bin> [--out <file>] [--dry-run]

With no --out the file is changed in place, after a copy beside it (<file>.before-complete-<time>). A save of another
size, format or version than 13.0.5's is left as it is (CompleteSave.NotKnown). Only bits are set, never cleared: the
base-game fighters selectable, the Challenges board cleared, every base-game song owned and known, the Mii outfits that
are not add-ons, the Vault's movies, the "how to play" pages read, and the milestones and notices for them marked as
already shown (see the top of CompleteSave.cs). The DLC fighters, spirits, gold, records, settings and online data are
not touched. Run it only on a save no game is writing."""
import argparse
import datetime
import shutil
import struct
import sys

SIZE, FORMAT, VERSION_1305 = 0x5B4AF8, 0x1B, 0xD005
FLAGS, BASE_FIGHTERS, MILESTONES, MILESTONES_REACHED, OLD_DARK_SAMUS = 0x53FF40, 74, 0x54FED8, 0x5506A8, 0x54FEC8
CHALLENGES, CHALLENGE_COUNT, BGM_OWNED, BGM_KNOWN = 0x555BB8, 124, 0x1D0, 0x5B45DC
HATS, BODIES, MOVIES, HELP, NOTICES = 0x20, 0x54, 0x30C, 0x310, 0x328
STARTERS = (0, 1, 2, 3, 5, 6, 7, 8)
FIGHTER_MILESTONES = [0] + list(range(2, 66))
BOARD_MILESTONES = [133, 134]
BGM_MASK = (
    "ffffffffdfffff7cfdfeffebffbfffffbfcbdf8984df7ffffffffffffffffdfffffffffffffffbfffffffffffffffbffffffffffffffa3ea3ff8fefff9ffffffffff0100000000000000"
    "b0ffbafffeff0b3effff7f00ffffffffffffffffff01b0fffffffff3ff0f8e0ffef7fbe5bfaaaaaaaaaaaaca377f1d53eaff679ce37fffbeefffe5fe25f8f7dfff03")
HATS_MASK, BODIES_MASK, MOVIES_MASK, HELP_MASK, NOTICES_MASK = "ffffffffffffffffff7f", "ffffffffffffffffffffffff", "ff01", "ffffffffffffff0f", "10"


def u32(d, o): return struct.unpack_from("<i", d, o)[0]
def u64(d, o): return struct.unpack_from("<Q", d, o)[0]


def not_known(d):
    """why d is not a save to change (None: it is one) - CompleteSave.NotKnown"""
    if len(d) != SIZE or u32(d, 0) != SIZE or u32(d, 4) != FORMAT:
        return f"not a system_data.bin of 13.0.5's layout ({len(d)} bytes)"
    if u32(d, 8) != VERSION_1305:
        return f"last written by another game version ({u32(d, 8):#x}): the game's next start updates it"
    for n in range(BASE_FIGHTERS):
        o = FLAGS + 8 * n
        if d[o] > 1 or d[o + 5] or d[o + 6] or d[o + 7]:
            return "the fighter table is not as expected"
    if any(d[FLAGS + 8 * n] != 1 for n in STARTERS):
        return "a starter fighter is not selectable"
    for m in FIGHTER_MILESTONES + BOARD_MILESTONES:
        r = u64(d, MILESTONES + 8 * m)
        if r and not r >> 63:
            return "the milestone table is not as expected"
    return None


def milestone_record(t, how):
    return (t.year | t.month << 12 | t.day << 16 | t.hour << 21 | t.minute << 26 | t.second << 32 | (how & 0xFF) << 48 | 1 << 63)


def or_mask(d, off, mask_hex):
    """the mask's bits set at off; how many were not set"""
    n = 0
    for i, m in enumerate(bytes.fromhex(mask_hex)):
        add = m & ~d[off + i] & 0xFF
        if add:
            n += bin(add).count("1")
            d[off + i] |= add
    return n


def mark_milestones(d, which, record):
    n = 0
    for m in which:
        reached = d[MILESTONES_REACHED + m // 8] >> (m % 8) & 1
        has = u64(d, MILESTONES + 8 * m) != 0
        if reached and has:
            continue
        if not has:
            struct.pack_into("<Q", d, MILESTONES + 8 * m, record)
        d[MILESTONES_REACHED + m // 8] |= 1 << (m % 8)
        n += 1
    return n


def complete_in(d, now):
    """d (a bytearray) completed in place; a dict of what changed, or None when d is not a save to change"""
    if not_known(d):
        return None
    c = {}
    order = max(d[FLAGS + 8 * n + 4] for n in range(BASE_FIGHTERS))
    fighters = []
    for n in range(BASE_FIGHTERS):
        o = FLAGS + 8 * n
        if d[o] == 1:
            continue
        if d[o + 4] == 0 and order < 255:
            order += 1
            d[o + 4] = order
        d[o] = 1
        d[o + 1] = d[o + 2] = d[o + 3] = 0
        fighters.append(n)
    c["fighters unlocked"] = len(fighters)
    c["milestones marked shown"] = (mark_milestones(d, FIGHTER_MILESTONES, milestone_record(now, 4))
                                    + mark_milestones(d, BOARD_MILESTONES, milestone_record(now, 2)))
    ch = bytearray((CHALLENGE_COUNT * 3 + 7) // 8)
    for k in range(CHALLENGE_COUNT):
        ch[3 * k // 8] |= 1 << (3 * k % 8)
        ch[(3 * k + 1) // 8] |= 1 << ((3 * k + 1) % 8)
    bit = lambda b: d[CHALLENGES + b // 8] >> (b % 8) & 1
    c["challenges cleared"] = sum(1 for k in range(CHALLENGE_COUNT) if not bit(3 * k) or not bit(3 * k + 1))
    or_mask(d, CHALLENGES, ch.hex())
    c["songs given"] = or_mask(d, BGM_OWNED, BGM_MASK)
    c["songs marked known"] = or_mask(d, BGM_KNOWN, BGM_MASK)
    c["Mii outfits"] = or_mask(d, HATS, HATS_MASK) + or_mask(d, BODIES, BODIES_MASK)
    c["movies"] = or_mask(d, MOVIES, MOVIES_MASK)
    c["help pages read"] = or_mask(d, HELP, HELP_MASK)
    c["notices marked shown"] = or_mask(d, NOTICES, NOTICES_MASK)
    old = u64(d, OLD_DARK_SAMUS)
    c["old unlock tool's record cleared"] = 0
    if old >> 63 == 1 and (old >> 48 & 0xFF) == 3:
        d[OLD_DARK_SAMUS:OLD_DARK_SAMUS + 8] = bytes(8)
        c["old unlock tool's record cleared"] = 1
    return c


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("save")
    ap.add_argument("--out")
    ap.add_argument("--dry-run", action="store_true")
    a = ap.parse_args()
    d = bytearray(open(a.save, "rb").read())
    why = not_known(d)
    if why:
        sys.exit(f"{a.save}: not changed, {why}")
    c = complete_in(d, datetime.datetime.now())
    print(", ".join(f"{v} {k}" for k, v in c.items()))
    if sum(c.values()) == 0:
        print("already complete: nothing to change")
        if a.out and not a.dry_run:
            open(a.out, "wb").write(d)
        return
    if a.dry_run:
        return
    out = a.out or a.save
    if not a.out:
        backup = f"{a.save}.before-complete-{datetime.datetime.now():%Y%m%d_%H%M%S}"
        shutil.copyfile(a.save, backup)
        print(f"the save before it: {backup}")
    with open(out + ".tmp", "wb") as f:
        f.write(d)
    shutil.move(out + ".tmp", out)
    print(f"wrote {out}")


if __name__ == "__main__":
    main()
