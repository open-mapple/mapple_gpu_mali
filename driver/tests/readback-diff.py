#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Compares two passes captured with VMG_CAPTURE_DRAWS (the phone's, and the same pass replayed on the Mac): for every
# draw and attachment both have, the pixels that differ by more than TOL in any channel. The first draw that differs
# is where the two GPUs part.
# Usage: readback-diff.py PHONE_PASS_DIR MAC_PASS_DIR [TOL]   (TOL default 2)
import os
import sys


def listing(d):
    out = {}
    with open(os.path.join(d, 'draws.txt')) as f:
        for line in f:
            w = line.split()
            if len(w) < 5 or w[4] == 'none':
                continue
            kv = dict(x.split('=') for x in w[4:])
            out[(int(w[1]), int(w[3]))] = kv
    return out


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__ or 'usage: readback-diff.py PHONE_PASS_DIR MAC_PASS_DIR [TOL]')
    a, b = sys.argv[1], sys.argv[2]
    tol = int(sys.argv[3]) if len(sys.argv) > 3 else 2
    la, lb = listing(a), listing(b)
    first = None
    for key in sorted(la):
        d, c = key
        if key not in lb:
            print(f'draw {d} att {c}: only on the phone')
            continue
        fa, fb = la[key], lb[key]
        if (fa['w'], fa['h'], fa['bpp']) != (fb['w'], fb['h'], fb['bpp']):
            print(f'draw {d} att {c}: sizes differ {fa} / {fb}')
            continue
        bpp = int(fa['bpp'])
        pa = open(os.path.join(a, f'd{d}-c{c}.bin'), 'rb').read()
        pb = open(os.path.join(b, f'd{d}-c{c}.bin'), 'rb').read()
        n = min(len(pa), len(pb)) // bpp
        bad, worst, at = 0, 0, None
        for i in range(n):
            o = i * bpp
            m = max(abs(pa[o + k] - pb[o + k]) for k in range(bpp))
            if m > tol:
                bad += 1
                if m > worst:
                    worst, at = m, i
        w = int(fa['w'])
        where = f', worst {worst} at {at % w},{at // w}: phone {list(pa[at * bpp:at * bpp + bpp])} ' \
                f'Mac {list(pb[at * bpp:at * bpp + bpp])}' if bad else ''
        print(f'draw {d} att {c} ({fa["fmt"]} {fa["w"]}x{fa["h"]}): {bad} of {n} pixels differ{where}')
        if bad and first is None:
            first = d
    print('first differing draw:', first if first is not None else 'none')


main()
