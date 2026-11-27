#!/bin/bash
# Offline test suite for dobby-routes-loader v0.2.0 (mocked curl & ip)
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOADER="${REPO_DIR}/dobby-routes-loader.sh"
TEST_ROOT="$(mktemp -d /tmp/dobby-loader-tests.XXXXXX)"
trap 'rm -rf "$TEST_ROOT"' EXIT

PASS=0
FAIL=0

assert_eq() {
    local actual="$1" expected="$2" msg="$3"
    if [[ "$actual" == "$expected" ]]; then
        echo "  PASS: $msg"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $msg (expected=${expected!r}, actual=${actual!r})" >&2
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" msg="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  PASS: $msg"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $msg (missing: $needle)" >&2
        FAIL=$((FAIL + 1))
    fi
}

setup_env() {
    local name="$1"
    ENV_DIR="${TEST_ROOT}/${name}"
    MOCK_BIN="${ENV_DIR}/bin"
    STATE_DIR="${ENV_DIR}/state"
    FIXTURES="${ENV_DIR}/fixtures"
    mkdir -p "$MOCK_BIN" "$STATE_DIR" "$FIXTURES"

    export MOCK_STATE="${ENV_DIR}/mock"
    mkdir -p "$MOCK_STATE"
    echo '[]' > "${MOCK_STATE}/routes_v4.json"
    echo '[]' > "${MOCK_STATE}/routes_v6.json"
    : > "${MOCK_STATE}/ip_batch_log.txt"
    : > "${MOCK_STATE}/curl_log.txt"
    echo "200" > "${MOCK_STATE}/curl_code_v4"
    echo "200" > "${MOCK_STATE}/curl_code_v6"
    echo '"etag-v4-1"' > "${MOCK_STATE}/etag_v4"
    echo '"etag-v6-1"' > "${MOCK_STATE}/etag_v6"

    cat > "${MOCK_BIN}/curl" <<'EOF'
#!/bin/bash
set -euo pipefail
hdr_file=""
out_file=""
inm=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -D) hdr_file="$2"; shift 2 ;;
        -o) out_file="$2"; shift 2 ;;
        -H)
            if [[ "$2" == If-None-Match:* ]]; then
                inm="${2#If-None-Match: }"
            fi
            shift 2
            ;;
        -w|--max-time|--retry) shift 2 ;;
        -*) shift ;;
        *) url="$1"; shift ;;
    esac
done

echo "url=$url inm=$inm" >> "${MOCK_STATE}/curl_log.txt"

if [[ "$url" == *v6* ]]; then
    body="${MOCK_STATE}/body_v6.txt"
    code="$(cat "${MOCK_STATE}/curl_code_v6")"
    etag="$(cat "${MOCK_STATE}/etag_v6")"
else
    body="${MOCK_STATE}/body_v4.txt"
    code="$(cat "${MOCK_STATE}/curl_code_v4")"
    etag="$(cat "${MOCK_STATE}/etag_v4")"
fi

if [[ "$code" == "FAIL" ]]; then
    exit 28
fi

if [[ -n "$inm" && "$inm" == "$etag" && "$code" == "200" ]]; then
    printf 'HTTP/1.1 304 Not Modified\r\nETag: %s\r\n\r\n' "$etag" > "$hdr_file"
    : > "$out_file"
    printf '304'
    exit 0
fi

printf 'HTTP/1.1 %s OK\r\nETag: %s\r\n\r\n' "$code" "$etag" > "$hdr_file"
if [[ -f "$body" ]]; then
    cp "$body" "$out_file"
else
    : > "$out_file"
fi
printf '%s' "$code"
EOF
    chmod +x "${MOCK_BIN}/curl"

    cat > "${MOCK_BIN}/ip" <<'EOF'
#!/bin/bash
set -euo pipefail
family="v4"
if [[ "${1:-}" == "-6" ]]; then
    family="v6"
    shift
elif [[ "${1:-}" == "-4" ]]; then
    family="v4"
    shift
fi

if [[ "${1:-}" == "-json" ]]; then
    cat "${MOCK_STATE}/routes_${family}.json"
    exit 0
fi

if [[ "${1:-}" == "-force" && "${2:-}" == "-batch" ]]; then
    batch_file="$3"
    {
        echo "--- BATCH ${family} ---"
        cat "$batch_file"
    } >> "${MOCK_STATE}/ip_batch_log.txt"

    python3 - "${MOCK_STATE}/routes_${family}.json" "$batch_file" "$family" <<'PYEOF'
import json
import sys

state_path, batch_path, family = sys.argv[1:4]
routes = json.load(open(state_path, encoding="utf-8"))
by_dst = {}
for item in routes:
    dst = item["dst"]
    if "/" not in dst:
        dst = dst + ("/128" if family == "v6" else "/32")
    by_dst[dst] = dict(item, dst=dst)

for raw in open(batch_path, encoding="utf-8"):
    parts = raw.strip().split()
    if len(parts) < 3:
        continue
    action, dst = parts[1], parts[2]
    if "/" not in dst:
        dst = dst + ("/128" if family == "v6" else "/32")
    if action == "del":
        by_dst.pop(dst, None)
    elif action == "replace":
        gw = ""
        dev = ""
        for i in range(3, len(parts) - 1):
            if parts[i] == "via":
                gw = parts[i + 1]
            elif parts[i] == "dev":
                dev = parts[i + 1]
        entry = {"dst": dst, "dev": dev}
        if gw:
            entry["gateway"] = gw
        by_dst[dst] = entry

json.dump(list(by_dst.values()), open(state_path, "w", encoding="utf-8"))
PYEOF
    exit 0
fi

echo "Unexpected mock ip args: $*" >&2
exit 1
EOF
    chmod +x "${MOCK_BIN}/ip"

    cat > "${MOCK_BIN}/logger" <<'EOF'
#!/bin/bash
exit 0
EOF
    chmod +x "${MOCK_BIN}/logger"

    CONF="${ENV_DIR}/loader.conf"
    cat > "$CONF" <<EOF
UPSTREAM_URL="https://example.test/v4.txt"
ROUTE_TABLE=111
NEXT_HOP="10.23.2.1"
OUTGOING_DEV="eth0"
PROTO="static"
STATE_DIR="${STATE_DIR}"
LOCK_FILE="${ENV_DIR}/loader.lock"
MIN_ROUTE_COUNT=3
MAX_PRIVATE_CIDRS=10
MAX_CHANGE_PCT=30
EXCLUDE_CIDRS=""
ENABLE_CACHE_FALLBACK=true
CURL_TIMEOUT=5
CURL_RETRIES=1
PROM_TEXTFILE="${ENV_DIR}/metrics.prom"
EOF
}

run_loader() {
    PATH="${MOCK_BIN}:${PATH}" bash "$LOADER" --config "$CONF" "$@"
}

# ---------------------------------------------------------------------------
# Test 1: Supernet private/reserved overlap guard & /32 normalization
# ---------------------------------------------------------------------------
echo "[Test 1] Supernet private/reserved overlap guard & /32 normalization"
setup_env "t1"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
# Total routes: 8
1.1.1.0/24
8.8.8.0/24
8.8.4.4/32
8.0.0.0/5
172.0.0.0/11
0.0.0.0/1
192.168.1.0/24
100.64.0.0/10
EOF
echo '[{"dst":"8.8.4.4","gateway":"10.23.2.1","dev":"eth0"}]' > "${MOCK_STATE}/routes_v4.json"

out="$(run_loader --force 2>&1)"
assert_contains "$out" "3 clean (5 rejected" "Rejects all 5 supernet/private CIDRs including 8.0.0.0/5 and 172.0.0.0/11"
assert_contains "$out" "Diff: +2 -0 =1" "Normalizes bare /32 host route 8.8.4.4 as unchanged"
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v4.json")" "3" "Exactly 3 clean routes installed"
assert_eq "$(jq -r '.[].dst' "${MOCK_STATE}/routes_v4.json" | grep -c '^8\.0\.0\.0/5$' || true)" "0" "8.0.0.0/5 not installed"

# ---------------------------------------------------------------------------
# Test 2: EXCLUDE_CIDRS does not count toward MAX_PRIVATE_CIDRS
# ---------------------------------------------------------------------------
echo "[Test 2] EXCLUDE_CIDRS separate from MAX_PRIVATE_CIDRS"
setup_env "t2"
{
    echo 'MAX_PRIVATE_CIDRS=0'
    echo 'EXCLUDE_CIDRS="11.0.0.0/8, 20.0.0.0/8"'
} >> "$CONF"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
8.8.8.0/24
9.9.9.0/24
11.1.0.0/16
20.2.0.0/16
EOF
out="$(run_loader 2>&1)"
assert_contains "$out" "3 clean (0 rejected, 2 excluded)" "Excludes 11/8 and 20/8 without tripping MAX_PRIVATE_CIDRS=0"
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v4.json")" "3" "Only 3 non-excluded routes installed"

# ---------------------------------------------------------------------------
# Test 3: Make-before-Break order (replace before del)
# ---------------------------------------------------------------------------
echo "[Test 3] Make-before-Break apply order"
setup_env "t3"
echo '[{"dst":"1.1.1.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"2.2.2.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"3.3.3.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"4.4.4.0/24","gateway":"10.23.2.1","dev":"eth0"}]' > "${MOCK_STATE}/routes_v4.json"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
2.2.2.0/24
3.3.3.0/24
5.5.5.0/24
EOF
run_loader >/dev/null 2>&1
replace_line="$(grep -n '^route replace 5.5.5.0/24' "${MOCK_STATE}/ip_batch_log.txt" | cut -d: -f1)"
del_line="$(grep -n '^route del 4.4.4.0/24' "${MOCK_STATE}/ip_batch_log.txt" | cut -d: -f1)"
assert_eq "$(( replace_line < del_line ))" "1" "route replace executes strictly before route del"

# ---------------------------------------------------------------------------
# Test 4: Next-hop change detection & direct P2P (empty NEXT_HOP)
# ---------------------------------------------------------------------------
echo "[Test 4] Next-hop change detection and direct P2P interface"
setup_env "t4"
echo '[{"dst":"1.1.1.0/24","gateway":"10.23.2.99","dev":"eth0"},{"dst":"8.8.8.0/24","gateway":"10.23.2.99","dev":"eth0"},{"dst":"9.9.9.0/24","gateway":"10.23.2.99","dev":"eth0"}]' > "${MOCK_STATE}/routes_v4.json"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
8.8.8.0/24
9.9.9.0/24
EOF
out="$(run_loader 2>&1)"
assert_contains "$out" "Diff: +3 -0 =0" "Detects mismatched gateway and replaces all 3 routes"
assert_eq "$(jq -r '.[0].gateway' "${MOCK_STATE}/routes_v4.json")" "10.23.2.1" "Gateway updated to 10.23.2.1"

# Direct P2P interface (empty NEXT_HOP)
{
    echo 'NEXT_HOP=""'
    echo 'OUTGOING_DEV="wg0"'
} >> "$CONF"
: > "${MOCK_STATE}/ip_batch_log.txt"
run_loader >/dev/null 2>&1
assert_contains "$(cat "${MOCK_STATE}/ip_batch_log.txt")" "route replace 1.1.1.0/24 dev wg0 table 111 proto static" "Empty NEXT_HOP omits via clause for P2P dev"

# ---------------------------------------------------------------------------
# Test 5: ETag 304 fast-path skip
# ---------------------------------------------------------------------------
echo "[Test 5] ETag HTTP 304 fast-path"
setup_env "t5"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
8.8.8.0/24
9.9.9.0/24
EOF
run_loader >/dev/null 2>&1
: > "${MOCK_STATE}/ip_batch_log.txt"
out="$(run_loader 2>&1)"
assert_contains "$out" "HTTP 304 Not Modified" "Second run hits ETag 304 fast path"
assert_eq "$(wc -l < "${MOCK_STATE}/ip_batch_log.txt")" "0" "No ip batch invoked on 304"

# ---------------------------------------------------------------------------
# Test 6: Boot-time offline local cache fallback when table is empty
# ---------------------------------------------------------------------------
echo "[Test 6] Offline boot-time cache fallback"
setup_env "t6"
cat > "${STATE_DIR}/last-applied.txt" <<'EOF'
1.1.1.0/24
8.8.8.0/24
9.9.9.0/24
EOF
echo "FAIL" > "${MOCK_STATE}/curl_code_v4"
out="$(run_loader 2>&1)"
assert_contains "$out" "falling back to cache" "Falls back to cache when fetch fails on empty table"
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v4.json")" "3" "Restored 3 routes from local cache"

# ---------------------------------------------------------------------------
# Test 7: MAX_CHANGE_PCT drift guardrail and --force override
# ---------------------------------------------------------------------------
echo "[Test 7] MAX_CHANGE_PCT guardrail and --force override"
setup_env "t7"
echo '[{"dst":"1.1.1.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"2.2.2.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"3.3.3.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"4.4.4.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"5.5.5.0/24","gateway":"10.23.2.1","dev":"eth0"},{"dst":"6.6.6.0/24","gateway":"10.23.2.1","dev":"eth0"}]' > "${MOCK_STATE}/routes_v4.json"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
2.2.2.0/24
3.3.3.0/24
EOF
if out="$(run_loader 2>&1)"; then
    assert_eq "failed" "passed" "50% drop should have been blocked by MAX_CHANGE_PCT=30"
else
    assert_contains "$out" "Re-run with --force" "Blocks 50% drop with MAX_CHANGE_PCT=30"
fi
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v4.json")" "6" "Table unchanged after guardrail abort"

run_loader --force >/dev/null 2>&1
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v4.json")" "3" "--force overrides drift guardrail"

# ---------------------------------------------------------------------------
# Test 8: IPv6 dual-stack sync, IPv6 reserved guard, --status, and Prometheus metrics
# ---------------------------------------------------------------------------
echo "[Test 8] IPv6 dual-stack sync, --status, and Prometheus metrics"
setup_env "t8"
{
    echo 'UPSTREAM_URL_V6="https://example.test/v6.txt"'
    echo 'NEXT_HOP_V6="fe80::1"'
    echo 'MIN_ROUTE_COUNT_V6=2'
} >> "$CONF"
cat > "${MOCK_STATE}/body_v4.txt" <<'EOF'
1.1.1.0/24
8.8.8.0/24
9.9.9.0/24
EOF
cat > "${MOCK_STATE}/body_v6.txt" <<'EOF'
2606:4700::/32
2001:4860::/32
2001:db8::/32
fc00::/7
fe80::/10
EOF
out="$(run_loader 2>&1)"
assert_contains "$out" "[IPv6] Fetched 5 routes -> 2 clean (3 rejected" "IPv6 guard rejects documentation/ULA/link-local"
assert_eq "$(jq 'length' "${MOCK_STATE}/routes_v6.json")" "2" "2 clean IPv6 routes installed"
assert_contains "$(cat "${ENV_DIR}/metrics.prom")" 'dobby_routes_loader_routes_total{family="ipv6",table="111"} 2' "Prometheus textfile contains IPv6 count"

status_out="$(run_loader --status 2>&1)"
assert_contains "$status_out" "IPv4: table=111" "--status reports IPv4"
assert_contains "$status_out" "IPv6: table=111" "--status reports IPv6"

echo ""
echo "Results: ${PASS} passed, ${FAIL} failed"
[[ "$FAIL" -eq 0 ]]
