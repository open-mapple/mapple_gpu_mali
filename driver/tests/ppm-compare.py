#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Two P6 pictures of the same size: PSNR, mean and largest channel difference, share of pixels differing by more than
# TOL, and where the worst pixels are by row and column band. OUT.ppm (optional) is the difference, amplified 8 times.
# Usage: ppm-compare.py A.ppm B.ppm [TOL] [OUT.ppm]   (TOL default 8)
import math
import sys


def read(path):
    data = open(path, 'rb').read()
    parts = data.split(None, 4)
    w, h = int(parts[1]), int(parts[2])
    return w, h, data[len(data) - w * h * 3:]


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    wa, ha, a = read(sys.argv[1])
    wb, hb, b = read(sys.argv[2])
    if (wa, ha) != (wb, hb):
        sys.exit(f'sizes differ: {wa}x{ha} / {wb}x{hb}')
    tol = int(sys.argv[3]) if len(sys.argv) > 3 else 8
    n = wa * ha
    sq = tot = worst = bad = 0
    bands = [0] * 8
    out = bytearray(n * 3)
    for i in range(n):
        m = 0
        for c in range(3):
            d = abs(a[3 * i + c] - b[3 * i + c])
            sq += d * d
            tot += d
            m = max(m, d)
            out[3 * i + c] = min(255, d * 8)
        worst = max(worst, m)
        if m > tol:
            bad += 1
            bands[min(7, (i // wa) * 8 // ha)] += 1
    mse = sq / (n * 3)
    psnr = 99.0 if mse == 0 else 10 * math.log10(255 * 255 / mse)
    print(f'{wa}x{ha}: PSNR {psnr:.1f} dB, mean diff {tot / (n * 3):.2f}, max {worst}, '
          f'{100 * bad / n:.2f}% of pixels differ by more than {tol}; by eighth of the height {bands}')
    if len(sys.argv) > 4:
        with open(sys.argv[4], 'wb') as f:
            f.write(b'P6 %d %d 255\n' % (wa, ha) + bytes(out))


main()
