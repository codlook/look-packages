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

# stripe: a failure to reach the API is an error the caller sees, never a bare null.
cat > "$T/stripe.py" <<'PY'
import http.server
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        status, body = {"/html": (502, b"<html>bad gateway</html>"), "/card": (402, b'{"error":{"type":"card_error"}}'),
                        "/odd": (500, b'{"detail":"x"}')}.get(self.path, (200, b'{"id":"pi_1"}'))
        self.send_response(status); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
http.server.HTTPServer(("127.0.0.1", 18096), H).serve_forever()
PY
python3 -I "$T/stripe.py" 2>/dev/null & SRV=$!
for _ in $(seq 1 50); do (echo > /dev/tcp/127.0.0.1/18096) 2>/dev/null && break; sleep 0.1; done
cat > "$T/app/stripe_t.lk" <<'LK'
use "pkg/stripe/stripe.lk"
function show($name, $r) {
    if ($r == null) { print($name . " null") } else {
        if ($r["error"] != null) { print($name . " " . $r["error"]["type"]) } else { print($name . " " . $r["id"]) }
    }
}
foreach (["/ok", "/html", "/card", "/odd"] as $p) { show($p, stripe_retrieve("sk_test_x", $p)) }
LK
cat > "$T/app/stripe_down.lk" <<'LK'
use "pkg/stripe/stripe.lk"
$r = stripe_create_payment_intent("sk_test_x", 1000, "usd")
if ($r != null && $r["error"] != null) { print("/down " . $r["error"]["type"]) } else { print("/down no error") }
LK
(cd "$T/app" && STRIPE_API_BASE=http://127.0.0.1:18096 LOOK_ALLOW_SSRF=1 timeout 30 "$LK" stripe_t.lk
 STRIPE_API_BASE=http://127.0.0.1:1 LOOK_ALLOW_SSRF=1 timeout 30 "$LK" stripe_down.lk) > "$T/out" 2>&1
kill $SRV; wait $SRV 2>/dev/null
for want in "/ok pi_1" "/html api_connection_error" "/card card_error" "/odd api_connection_error" "/down api_connection_error"; do
    grep -qx "$want" "$T/out" && ok "stripe: $want" || { bad "stripe: wanted '$want'"; grep -E "^${want% *} |rror" "$T/out" | head -3 | sed 's/^/      /'; }
done

echo "-- package tests --"
for t in "$T"/app/pkg/*/test_*.lk; do
    n=${t#"$T/app/pkg/"}
    case "$n" in firebase/*) [ -z "${FIREBASE_SA:-}" ] && { echo "  skip $n (needs a Firebase service account: FIREBASE_SA)"; continue; } ;; esac
    if (cd "$(dirname "$t")" && timeout 60 "$LK" "$(basename "$t")") > "$T/out" 2>&1 && ! grep -q 'FAIL' "$T/out"; then ok "$n"
    else bad "$n"; grep -E 'FAIL|rror' "$T/out" | head -5 | sed 's/^/      /'; fi
done

[ $fail = 0 ] && echo "PASS" || echo "FAIL"
exit $fail
