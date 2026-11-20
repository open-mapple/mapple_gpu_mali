#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# A phone pass captured with VMG_CAPTURE_DRAWS, replayed on this driver on the Mac with the same per-draw readback
# (llvmpipe, VMG_NO_PUSH: llvmpipe ignores pushed vertex constants), then compared draw by draw (readback-diff.py).
# Usage (in driver/): tests/readback-compare.sh PHONE_PASS_DIR LIBRARY [cafetch-replay overrides, e.g. fnlog=VMGERR]
set -e
P=$1; L=$2; shift 2
T=$(getconf DARWIN_USER_TEMP_DIR)
touch "${T}vmg-capture" "${T}vmg-capture-all"
VMG_CAPTRACE=1 VMG_CAPTURE_DRAWS=2 VMG_NO_PUSH=1 out/macos/cafetch-replay "$P" "$L" - "$@" > /dev/null 2>&1 || true
rm -f "${T}vmg-capture" "${T}vmg-capture-all"
M=$(ls -td "${T}"vmg-stats/pass-* | head -1)
echo "Mac pass: $M"
python3 -I tests/readback-diff.py "$P" "$M"
