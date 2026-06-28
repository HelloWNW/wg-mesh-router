#!/usr/bin/env python3
"""
Order WireGuard .conf files for one slot, with exit-deduplication.

Each successive candidate is made to differ from the previous attempt in BOTH
entry (Endpoint IP) and exit (Peer PublicKey) where possible; exit weighted
higher. main pool is emitted before sub pool.

Any candidate whose exit (Peer PublicKey) is in <exclude_exits_csv> is dropped
entirely. This is how we keep the 3 slots on distinct exits: when assigning /
failing-over / rotating a slot, the watchdog passes the exits currently held by
the OTHER slots (and, for a forced rotation, the slot's own current exit).

Output (TAB-separated, one per line):  pool  path  name  entry  exit

Usage: order.py <prev_entry> <prev_exit> <exclude_exits_csv>
"""
import os
import sys
import glob
import random
import signal

try:
    signal.signal(signal.SIGPIPE, signal.SIG_DFL)   # quiet exit if reader closes early
except (AttributeError, ValueError):
    pass


def parse(path):
    entry = exit_ = None
    section = None
    try:
        with open(path) as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                if s.startswith("["):
                    section = s.lower()
                    continue
                if "=" not in s:
                    continue
                k, v = s.split("=", 1)
                k = k.strip().lower()
                v = v.strip()
                if k == "endpoint":
                    entry = v.split("]")[0].lstrip("[") if v.startswith("[") else v.rsplit(":", 1)[0]
                elif k == "publickey" and section == "[peer]":
                    exit_ = v
    except OSError:
        pass
    return entry or "", exit_ or ""


def load(directory, exclude_exits):
    items = []
    for p in sorted(glob.glob(os.path.join(directory, "*.conf"))):
        e, x = parse(p)
        if x in exclude_exits:
            continue
        items.append({"path": p, "name": os.path.splitext(os.path.basename(p))[0],
                      "entry": e, "exit": x})
    return items


def order(items, pe, px):
    pool = items[:]
    random.shuffle(pool)
    out = []
    while pool:
        best, best_score = None, -1
        for it in pool:
            score = (2 if it["exit"] != px else 0) + (1 if it["entry"] != pe else 0)
            if score > best_score:
                best_score, best = score, it
        out.append(best)
        pe, px = best["entry"], best["exit"]
        pool.remove(best)
    return out, pe, px


def main():
    prev_entry = sys.argv[1] if len(sys.argv) > 1 else ""
    prev_exit = sys.argv[2] if len(sys.argv) > 2 else ""
    exclude_csv = sys.argv[3] if len(sys.argv) > 3 else ""
    exclude_exits = {e for e in exclude_csv.split(",") if e}

    main_dir = os.environ.get("MAIN_DIR", "/wireguard/main")
    sub_dir = os.environ.get("SUB_DIR", "/wireguard/sub")

    main_items, pe, px = order(load(main_dir, exclude_exits), prev_entry, prev_exit)
    sub_items, _, _ = order(load(sub_dir, exclude_exits), pe, px)

    try:
        for pool_name, arr in (("main", main_items), ("sub", sub_items)):
            for it in arr:
                print("\t".join([pool_name, it["path"], it["name"], it["entry"], it["exit"]]))
        sys.stdout.flush()
    except BrokenPipeError:
        try:
            os.dup2(os.open(os.devnull, os.O_WRONLY), sys.stdout.fileno())
        except Exception:
            pass
        os._exit(0)


if __name__ == "__main__":
    main()
