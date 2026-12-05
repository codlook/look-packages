#!/usr/bin/env bash
# Every package compiles, every example.lk runs the way its README says (`lk example.lk` next to a
# pkg/<name>/ copy, which is how `lk install` lays it out), and the package tests pass.
# Usage: ci/test.sh <lk> <lk-fcgi>
set -u
LK=$(realpath "$1"); ROOT=$(cd "$(dirname "$0")/.." && pwd)
export LOOK_SECRET=${LOOK_SECRET:-ci-only-secret-0123456789abcdef0123456789abcdef}
fail=0; ok() { echo "  ok   $1"; }; bad() { echo "  FAIL $1"; fail=1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/app/pkg"
for d in "$ROOT"/*/; do [ -f "$d/look.json" ] && cp -r "$d" "$T/app/pkg/"; done

echo "-- compile --"
for f in "$T"/app/pkg/*/*.lk; do
    n=${f#"$T/app/pkg/"}
    if (cd "$(dirname "$f")" && "$LK" --check "$(basename "$f")") > "$T/out" 2>&1; then ok "$n"
    else bad "$n"; head -3 "$T/out" | sed 's/^/      /'; fi
done

echo "-- examples --"
# image/example.lk reads logo.png; write a valid one (140x120, RGB) — the example crops 120x100 at 20,20 first.
python3 - "$T/app/logo.png" <<'PY'
import struct, sys, zlib
w, h = 140, 120
raw = b"".join(b"\x00" + bytes(sum(([x % 256, y % 256, 120] for x in range(w)), [])) for y in range(h))
def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
open(sys.argv[1], "wb").write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                              + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))
PY
for e in "$T"/app/pkg/*/example.lk; do
    n=$(basename "$(dirname "$e")")
    # tcmb reads the Central Bank's site, which CI machines do not reach: compiled above, not run here.
    if [ "$n" = tcmb ] && [ -z "${TCMB_LIVE:-}" ]; then echo "  skip $n/example.lk (needs tcmb.gov.tr; TCMB_LIVE=1 runs it)"; continue; fi
    cp "$e" "$T/app/example.lk"
    if (cd "$T/app" && timeout 60 "$LK" example.lk) > "$T/out" 2>&1 && ! grep -qiE '^(runtime )?error' "$T/out"; then ok "$n/example.lk"
    else bad "$n/example.lk"; tail -4 "$T/out" | sed 's/^/      /'; fi
done
# A crop region outside the image gives a clear error (it used to be "Array index out of bounds").
printf '%s\n' 'use "pkg/image/image.lk"' '$img = image_load(file::read("logo.png"));' \
    'try { image_crop($img, 100, 20, 120, 100); print("NO ERROR"); } catch ($e) { print("caught: " . $e); }' > "$T/app/crop.lk"
(cd "$T/app" && timeout 60 "$LK" crop.lk) > "$T/out" 2>&1
grep -q 'caught: image_crop: the region 100,20 120x100 is outside the image (140x120)' "$T/out" \
    && ok "image_crop outside the image: a clear error" || { bad "image_crop outside the image"; tail -3 "$T/out" | sed 's/^/      /'; }

echo "-- package tests --"
for t in "$T"/app/pkg/*/test_*.lk; do
    n=${t#"$T/app/pkg/"}
    case "$n" in firebase/*) [ -z "${FIREBASE_SA:-}" ] && { echo "  skip $n (needs a Firebase service account: FIREBASE_SA)"; continue; } ;; esac
    if (cd "$(dirname "$t")" && timeout 60 "$LK" "$(basename "$t")") > "$T/out" 2>&1 && ! grep -q 'FAIL' "$T/out"; then ok "$n"
    else bad "$n"; grep -E 'FAIL|rror' "$T/out" | head -5 | sed 's/^/      /'; fi
done

[ $fail = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
