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

# iyzico: paths, methods, bodies and signatures; the stand-in computes the HMAC on its own.
cat > "$T/iyzico.py" <<'PY'
import base64, hashlib, hmac, http.server, json, sys
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def serve(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        auth = self.headers.get("Authorization", "")
        ok = False
        if auth.startswith("IYZWSv2 "):
            p = dict(x.split(":", 1) for x in base64.b64decode(auth[8:]).decode().split("&"))
            want = hmac.new(b"SECRET", (p["randomKey"] + self.path + body).encode(), hashlib.sha256).hexdigest()
            ok = p["apiKey"] == "API" and p["signature"] == want
        sys.stdout.write("REQ %s %s %s %s\n" % (self.command, self.path, "signed" if ok else "BADSIG",
                         ",".join(sorted(json.loads(body).keys())))); sys.stdout.flush()
        out = b'{"status":"success"}'
        self.send_response(200); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
    do_POST = do_DELETE = serve
http.server.HTTPServer(("127.0.0.1", 18097), H).serve_forever()
PY
python3 -I "$T/iyzico.py" > "$T/iyzico.log" 2>/dev/null & SRV=$!
for _ in $(seq 1 50); do (echo > /dev/tcp/127.0.0.1/18097) 2>/dev/null && break; sleep 0.1; done
# signatures iyzico would send, made outside LOOK
sig() { python3 -c 'import hmac,hashlib,sys; print(hmac.new(b"SECRET", sys.argv[1].encode(), hashlib.sha256).hexdigest())' "$1"; }
CB=$(sig "data1:conv1:1:pay1:success"); CB_EMPTY=$(sig "::1:22484292:success")
PAY=$(sig "22416032:TRY:B1:conv1:10.5:50"); PAY_INT=$(sig "1:TRY:B1:c:100:0.1")
cat > "$T/app/iyz.lk" <<LK
use "pkg/iyzico/iyzico.lk"
use json
\$c = iyzico_config("API", "SECRET", true)
\$c["base_url"] = "http://127.0.0.1:18097"
iyzico_pay(\$c, ["price" => "1.0"])
iyzico_3ds_complete(\$c, "conv1", "pay1", "data1")
iyzico_installments(\$c, "554960", "100.0")
\$d = iyzico_card_delete(\$c, "ck", "ct")
print("delete " . \$d["status"])
function say(\$n, \$v) { if (\$v) { print("yes " . \$n) } else { print("no " . \$n) } }
\$p = ["conversationData" => "data1", "conversationId" => "conv1", "mdStatus" => "1", "paymentId" => "pay1", "status" => "success", "signature" => "$CB"]
say("callback", iyzico_verify_callback(\$c, \$p))
\$p["mdStatus"] = "0"
say("callback_changed", iyzico_verify_callback(\$c, \$p))
say("callback_missing_fields", iyzico_verify_callback(\$c, ["mdStatus" => "1", "paymentId" => "22484292", "status" => "success", "signature" => "$CB_EMPTY"]))
say("callback_unsigned", iyzico_verify_callback(\$c, ["status" => "success"]))
say("payment_strings", iyzico_verify_payment(\$c, ["paymentId" => "22416032", "currency" => "TRY", "basketId" => "B1", "conversationId" => "conv1", "paidPrice" => "10.50", "price" => "50.00", "signature" => "$PAY"]))
\$r = json::decode("{\\"paymentId\\":\\"1\\",\\"currency\\":\\"TRY\\",\\"basketId\\":\\"B1\\",\\"conversationId\\":\\"c\\",\\"paidPrice\\":100.0,\\"price\\":0.10,\\"signature\\":\\"$PAY_INT\\"}")
say("payment_numbers", iyzico_verify_payment(\$c, \$r))
\$r["price"] = 0.2
say("payment_changed", iyzico_verify_payment(\$c, \$r))
try { iyzico_config("API", env("LK_TEST_UNSET"), true); print("empty_secret accepted") } catch (\$e) { print("empty_secret refused") }
LK
(cd "$T/app" && LOOK_ALLOW_SSRF=1 timeout 30 "$LK" iyz.lk) > "$T/out" 2>&1
kill $SRV; wait $SRV 2>/dev/null
cat "$T/iyzico.log" >> "$T/out"
for want in "REQ POST /payment/auth signed currency,installment,locale,paymentChannel,paymentGroup,price" \
            "REQ POST /payment/3dsecure/auth signed conversationData,conversationId,locale,paymentId" \
            "REQ POST /payment/iyzipos/installment signed binNumber,currency,locale,price" \
            "REQ DELETE /cardstorage/card signed cardToken,cardUserKey,locale" "delete success" \
            "yes callback" "no callback_changed" "yes callback_missing_fields" "no callback_unsigned" \
            "yes payment_strings" "yes payment_numbers" "no payment_changed" "empty_secret refused"; do
    grep -qxF "$want" "$T/out" && ok "iyzico: $want" || { bad "iyzico: wanted '$want'"; grep -E "REQ|rror|${want##* }" "$T/out" | head -4 | sed 's/^/      /'; }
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
