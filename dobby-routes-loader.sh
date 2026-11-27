#!/bin/bash
# dobby-routes-loader — Fetch non-China routes and sync them into Linux routing tables.
# Designed for VyOS routers with BGP redistribution from a numbered table (IPv4 & IPv6).
#
# Usage: dobby-routes-loader.sh [--help] [--dry-run] [--force] [--status] [--config PATH]
#
# See dobby-routes-loader.conf for configuration.

set -euo pipefail
export PATH="${PATH:-/usr/bin:/bin}:/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

VERSION="0.2.0"

# ---------------------------------------------------------------------------
# Defaults (overridden by config file)
# ---------------------------------------------------------------------------
UPSTREAM_URL=""
ROUTE_TABLE=111
NEXT_HOP=""
OUTGOING_DEV=""
PROTO="static"
LOG_TAG="dobby-routes-loader"
STATE_DIR="/config/user-data/dobby-routes-loader"
MIN_ROUTE_COUNT=1000
MAX_PRIVATE_CIDRS=10
MAX_CHANGE_PCT=30
EXCLUDE_CIDRS=""
ENABLE_CACHE_FALLBACK=true
CURL_TIMEOUT=60
CURL_RETRIES=3
PROM_TEXTFILE=""

# Optional IPv6 support (disabled unless UPSTREAM_URL_V6 is set)
UPSTREAM_URL_V6=""
ROUTE_TABLE_V6=""
NEXT_HOP_V6=""
OUTGOING_DEV_V6=""
MIN_ROUTE_COUNT_V6=500

# ---------------------------------------------------------------------------
# Runtime flags
# ---------------------------------------------------------------------------
DRY_RUN=false
FORCE=false
SHOW_STATUS=false
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${SCRIPT_DIR}/dobby-routes-loader.conf"
LOCK_FILE="/var/lock/dobby-routes-loader.lock"
LOCK_FD=9
TMPDIR_WORK=""
TOTAL_ERRORS=0
FINAL_V4_COUNT=0
FINAL_V6_COUNT=0

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
log_info()  { logger -t "$LOG_TAG" -p user.info    -- "$*" 2>/dev/null || true; echo "[INFO]  $*"; }
log_warn()  { logger -t "$LOG_TAG" -p user.warning -- "$*" 2>/dev/null || true; echo "[WARN]  $*" >&2; }
log_err()   { logger -t "$LOG_TAG" -p user.err     -- "$*" 2>/dev/null || true; echo "[ERROR] $*" >&2; }

die() { log_err "$*"; exit 1; }

# shellcheck disable=SC2317,SC2329
cleanup() {
    [[ -n "${TMPDIR_WORK}" && -d "${TMPDIR_WORK}" ]] && rm -rf "${TMPDIR_WORK}"
}
trap cleanup EXIT

usage() {
    cat <<EOF
dobby-routes-loader v${VERSION} — sync non-China routes into Linux kernel routing tables

Usage:
  dobby-routes-loader.sh [OPTIONS]

Options:
  --help          Show this help and VyOS deployment instructions
  --dry-run       Fetch, validate, diff — but do not modify routing tables
  --force         Bypass ETag 304 cache skip and MAX_CHANGE_PCT drift guardrail
  --status        Show current routing table, cache, and last-run status (read-only)
  --config PATH   Path to config file (default: ./dobby-routes-loader.conf)

VyOS deployment:

  # 1. Copy files to the persistent scripts directory:
  cp dobby-routes-loader.sh dobby-routes-loader.conf /config/scripts/
  chmod +x /config/scripts/dobby-routes-loader.sh

  # 2. Configure the task scheduler (runs every 6 hours, aligned with dobby-routes):
  configure
  set system task-scheduler task dobby crontab-spec '30 */6 * * *'
  set system task-scheduler task dobby executable path '/config/scripts/dobby-routes-loader.sh'
  commit
  save

  # 3. Repopulate routes on boot — add to post-config hook:
  echo '/config/scripts/dobby-routes-loader.sh' >> /config/scripts/vyos-postconfig-bootup.script

  # 4. BGP redistribution (VyOS 1.4.2+):
  configure
  set protocols bgp address-family ipv4-unicast redistribute table 111
  # Optional IPv6:
  # set protocols bgp address-family ipv6-unicast redistribute table 111
  commit
  save
EOF
    exit 0
}

# ---------------------------------------------------------------------------
# Phase 0: Parse arguments & load config
# ---------------------------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        --help)    usage ;;
        --dry-run) DRY_RUN=true; shift ;;
        --force)   FORCE=true; shift ;;
        --status)  SHOW_STATUS=true; shift ;;
        --config)
            [[ $# -ge 2 ]] || die "--config requires a path argument"
            CONF_FILE="$2"
            shift 2
            ;;
        *)         die "Unknown option: $1. Use --help for usage." ;;
    esac
done

[[ -f "$CONF_FILE" ]] || die "Config file not found: $CONF_FILE"
# shellcheck source=/dev/null
source "$CONF_FILE"

[[ -n "$UPSTREAM_URL" ]] || die "UPSTREAM_URL is not set in $CONF_FILE"
[[ -n "$OUTGOING_DEV" ]] || die "OUTGOING_DEV is not set in $CONF_FILE"
[[ -n "$ROUTE_TABLE_V6" ]] || ROUTE_TABLE_V6="$ROUTE_TABLE"
[[ -n "$OUTGOING_DEV_V6" ]] || OUTGOING_DEV_V6="$OUTGOING_DEV"

# ---------------------------------------------------------------------------
# Core helpers: kernel table reading, filtering, diffing, applying
# ---------------------------------------------------------------------------
read_current_routes() {
    local family="$1"
    local table="$2"
    local expected_gw="$3"
    local expected_dev="$4"
    local out_all="$5"
    local out_matching="$6"

    local ip_flag="-4"
    local host_suffix="/32"
    if [[ "$family" == "v6" ]]; then
        ip_flag="-6"
        host_suffix="/128"
    fi

    : > "$out_all"
    : > "$out_matching"

    if command -v jq &>/dev/null; then
        local json_out
        json_out="$(ip "$ip_flag" -json route show table "$table" proto "$PROTO" 2>/dev/null || echo '[]')"
        [[ -n "$json_out" ]] || json_out='[]'

        printf '%s\n' "$json_out" | jq -r --arg suf "$host_suffix" '
            .[] | select(.dst != null and .dst != "default")
            | (.dst | if contains("/") then . else . + $suf end)
        ' 2>/dev/null | sort -u > "$out_all" || true

        printf '%s\n' "$json_out" | jq -r \
            --arg suf "$host_suffix" \
            --arg gw "$expected_gw" \
            --arg dev "$expected_dev" '
            .[]
            | select(.dst != null and .dst != "default")
            | select((.gateway // "") == $gw and (.dev // "") == $dev)
            | (.dst | if contains("/") then . else . + $suf end)
        ' 2>/dev/null | sort -u > "$out_matching" || true
    else
        ip "$ip_flag" route show table "$table" proto "$PROTO" 2>/dev/null | awk \
            -v suf="$host_suffix" \
            -v egw="$expected_gw" \
            -v edev="$expected_dev" \
            -v f_all="$out_all" \
            -v f_match="$out_matching" '
            {
                dst = $1
                if (dst == "default") next
                if (dst == "blackhole" || dst == "unreachable" || dst == "prohibit") {
                    dst = $2
                }
                if (dst == "") next
                if (index(dst, "/") == 0) dst = dst suf
                gw = ""; dev = ""
                for (i = 2; i <= NF; i++) {
                    if ($i == "via" && i < NF) gw = $(i + 1)
                    if ($i == "dev" && i < NF) dev = $(i + 1)
                }
                print dst > f_all
                if (gw == egw && dev == edev) {
                    print dst > f_match
                }
            }
        ' || true
        sort -u "$out_all" -o "$out_all"
        sort -u "$out_matching" -o "$out_matching"
    fi
}

filter_ipv4_cidrs() {
    local input_file="$1"
    local clean_file="$2"
    local reject_file="$3"
    local excluded_file="$4"
    local invalid_file="$5"
    local excludes="$6"

    : > "$clean_file"
    : > "$reject_file"
    : > "$excluded_file"
    : > "$invalid_file"

    awk -v clean_file="$clean_file" \
        -v reject_file="$reject_file" \
        -v excluded_file="$excluded_file" \
        -v invalid_file="$invalid_file" \
        -v excludes="$excludes" '
    function pow2(n,    r, i) {
        r = 1
        for (i = 0; i < n; i++) r *= 2
        return r
    }
    function parse_v4(cidr, out,    n, p, o, i, v, ip_int, block, s, e) {
        if (cidr !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+\/[0-9]+$/) return 0
        split(cidr, p, "/")
        n = int(p[2])
        if (n < 1 || n > 32) return 0
        split(p[1], o, ".")
        ip_int = 0
        for (i = 1; i <= 4; i++) {
            v = int(o[i])
            if (v < 0 || v > 255) return 0
            ip_int = ip_int * 256 + v
        }
        block = pow2(32 - n)
        s = int(ip_int / block) * block
        e = s + block - 1
        out["start"] = s
        out["end"] = e
        out["prefix"] = n
        out["norm"] = sprintf("%d.%d.%d.%d/%d",
            int(s / 16777216) % 256,
            int(s / 65536) % 256,
            int(s / 256) % 256,
            s % 256, n)
        return 1
    }
    function add_reserved(cidr,    tmp) {
        if (parse_v4(cidr, tmp)) {
            res_count++
            res_start[res_count] = tmp["start"]
            res_end[res_count] = tmp["end"]
        }
    }
    function add_excluded(cidr,    tmp) {
        if (parse_v4(cidr, tmp)) {
            exc_count++
            exc_start[exc_count] = tmp["start"]
            exc_end[exc_count] = tmp["end"]
        }
    }
    BEGIN {
        res_count = 0
        exc_count = 0
        # IANA IPv4 Special-Purpose Address Registry + Multicast + Reserved
        add_reserved("0.0.0.0/8")         # RFC 791  - This network
        add_reserved("10.0.0.0/8")        # RFC 1918 - Private use
        add_reserved("100.64.0.0/10")     # RFC 6598 - CGNAT
        add_reserved("127.0.0.0/8")       # RFC 1122 - Loopback
        add_reserved("169.254.0.0/16")    # RFC 3927 - Link-local
        add_reserved("172.16.0.0/12")     # RFC 1918 - Private use
        add_reserved("192.0.0.0/24")      # RFC 6890 - IETF protocol assignments
        add_reserved("192.0.2.0/24")      # RFC 5737 - TEST-NET-1
        add_reserved("192.31.196.0/24")   # RFC 7535 - AS112-v4
        add_reserved("192.52.193.0/24")   # RFC 7450 - AMT
        add_reserved("192.88.99.0/24")    # RFC 7526 - Deprecated 6to4
        add_reserved("192.168.0.0/16")    # RFC 1918 - Private use
        add_reserved("192.175.48.0/24")   # RFC 7534 - Direct Delegation AS112
        add_reserved("198.18.0.0/15")     # RFC 2544 - Benchmarking
        add_reserved("198.51.100.0/24")   # RFC 5737 - TEST-NET-2
        add_reserved("203.0.113.0/24")    # RFC 5737 - TEST-NET-3
        add_reserved("224.0.0.0/4")       # RFC 5771 - Multicast
        add_reserved("240.0.0.0/4")       # RFC 1112 - Reserved

        # Optional user-configured EXCLUDE_CIDRS (IPv4 entries only; tracked separately)
        gsub(/,/, " ", excludes)
        ex_n = split(excludes, ex_arr, /[[:space:]]+/)
        for (i = 1; i <= ex_n; i++) {
            if (ex_arr[i] != "" && index(ex_arr[i], ":") == 0) {
                add_excluded(ex_arr[i])
            }
        }
    }
    {
        line = $0
        sub(/^[[:space:]]+/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (line == "" || substr(line, 1, 1) == "#") next
        if (!parse_v4(line, cur)) {
            print line > invalid_file
            next
        }
        blocked = 0
        for (i = 1; i <= res_count; i++) {
            if (cur["start"] <= res_end[i] && cur["end"] >= res_start[i]) {
                blocked = 1
                break
            }
        }
        if (blocked) {
            print cur["norm"] > reject_file
            next
        }
        user_excluded = 0
        for (i = 1; i <= exc_count; i++) {
            if (cur["start"] <= exc_end[i] && cur["end"] >= exc_start[i]) {
                user_excluded = 1
                break
            }
        }
        if (user_excluded) {
            print cur["norm"] > excluded_file
        } else {
            print cur["norm"] > clean_file
        }
    }
    ' "$input_file"
}

filter_ipv6_cidrs() {
    local input_file="$1"
    local clean_file="$2"
    local reject_file="$3"
    local excluded_file="$4"
    local invalid_file="$5"
    local excludes="$6"

    command -v python3 &>/dev/null || die "IPv6 support requires python3"

    python3 - "$input_file" "$clean_file" "$reject_file" "$excluded_file" "$invalid_file" "$excludes" <<'PYEOF'
import ipaddress
import sys

in_path, clean_path, reject_path, excluded_path, invalid_path, excludes_raw = sys.argv[1:7]

GLOBAL_UNICAST = ipaddress.IPv6Network("2000::/3")
RESERVED = [
    ipaddress.IPv6Network(c)
    for c in (
        "::/128",
        "::1/128",
        "::ffff:0:0/96",
        "::ffff:0:0:0/96",
        "64:ff9b::/96",
        "64:ff9b:1::/48",
        "100::/64",
        "2001::/32",
        "2001:2::/48",
        "2001:10::/28",
        "2001:db8::/32",
        "2002::/16",
        "3fff::/20",
        "5f00::/16",
        "fc00::/7",
        "fe80::/10",
        "ff00::/8",
    )
]

EXCLUDED = []
for token in excludes_raw.replace(",", " ").split():
    if ":" in token:
        try:
            EXCLUDED.append(ipaddress.IPv6Network(token, strict=False))
        except ValueError:
            pass

with (
    open(in_path, encoding="utf-8") as fin,
    open(clean_path, "w", encoding="utf-8") as fclean,
    open(reject_path, "w", encoding="utf-8") as frej,
    open(excluded_path, "w", encoding="utf-8") as fexc,
    open(invalid_path, "w", encoding="utf-8") as finv,
):
    for raw in fin:
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "/" not in line:
            finv.write(line + "\n")
            continue
        try:
            net = ipaddress.IPv6Network(line, strict=False)
        except ValueError:
            finv.write(line + "\n")
            continue
        if net.prefixlen < 1 or net.prefixlen > 128:
            finv.write(line + "\n")
            continue
        if (not net.subnet_of(GLOBAL_UNICAST)) or any(net.overlaps(r) for r in RESERVED):
            frej.write(str(net) + "\n")
        elif any(net.overlaps(e) for e in EXCLUDED):
            fexc.write(str(net) + "\n")
        else:
            fclean.write(str(net) + "\n")
PYEOF
}

write_prometheus_metrics() {
    [[ -n "$PROM_TEXTFILE" ]] || return 0
    local prom_dir
    prom_dir="$(dirname "$PROM_TEXTFILE")"
    mkdir -p "$prom_dir"
    local tmp_prom
    tmp_prom="$(mktemp "${prom_dir}/.dobby-routes-loader.XXXXXX")"
    local now_ts
    now_ts="$(date +%s)"
    {
        echo "# HELP dobby_routes_loader_last_run_timestamp_seconds Unix timestamp of last loader run"
        echo "# TYPE dobby_routes_loader_last_run_timestamp_seconds gauge"
        echo "dobby_routes_loader_last_run_timestamp_seconds ${now_ts}"
        echo "# HELP dobby_routes_loader_routes_total Number of routes installed in kernel table"
        echo "# TYPE dobby_routes_loader_routes_total gauge"
        echo "dobby_routes_loader_routes_total{family=\"ipv4\",table=\"${ROUTE_TABLE}\"} ${FINAL_V4_COUNT}"
        if [[ -n "$UPSTREAM_URL_V6" ]]; then
            echo "dobby_routes_loader_routes_total{family=\"ipv6\",table=\"${ROUTE_TABLE_V6}\"} ${FINAL_V6_COUNT}"
        fi
        echo "# HELP dobby_routes_loader_last_run_errors Number of route apply errors on last run"
        echo "# TYPE dobby_routes_loader_last_run_errors gauge"
        echo "dobby_routes_loader_last_run_errors ${TOTAL_ERRORS}"
    } > "$tmp_prom"
    mv "$tmp_prom" "$PROM_TEXTFILE"
}

show_status_report() {
    TMPDIR_WORK="$(mktemp -d /tmp/dobby-routes-loader.XXXXXX)"
    echo "dobby-routes-loader v${VERSION}"
    echo "Config: ${CONF_FILE}"
    echo "State dir: ${STATE_DIR}"
    if [[ -f "${STATE_DIR}/last-run" ]]; then
        echo "Last run: $(cat "${STATE_DIR}/last-run")"
    else
        echo "Last run: never"
    fi

    local cur_all="${TMPDIR_WORK}/st_v4_all.txt"
    local cur_match="${TMPDIR_WORK}/st_v4_match.txt"
    read_current_routes "v4" "$ROUTE_TABLE" "$NEXT_HOP" "$OUTGOING_DEV" "$cur_all" "$cur_match"
    local v4_cur v4_match v4_cache=0
    v4_cur=$(wc -l < "$cur_all")
    v4_match=$(wc -l < "$cur_match")
    [[ -f "${STATE_DIR}/last-applied.txt" ]] && v4_cache=$(wc -l < "${STATE_DIR}/last-applied.txt")
    echo "IPv4: table=${ROUTE_TABLE} dev=${OUTGOING_DEV} gw=${NEXT_HOP:-direct} kernel=${v4_cur} (matching=${v4_match}) cache=${v4_cache}"
    echo "  upstream: ${UPSTREAM_URL}"
    [[ -f "${STATE_DIR}/etag-v4" ]] && echo "  etag: $(cat "${STATE_DIR}/etag-v4")"

    if [[ -n "$UPSTREAM_URL_V6" ]]; then
        local cur6_all="${TMPDIR_WORK}/st_v6_all.txt"
        local cur6_match="${TMPDIR_WORK}/st_v6_match.txt"
        read_current_routes "v6" "$ROUTE_TABLE_V6" "$NEXT_HOP_V6" "$OUTGOING_DEV_V6" "$cur6_all" "$cur6_match"
        local v6_cur v6_match v6_cache=0
        v6_cur=$(wc -l < "$cur6_all")
        v6_match=$(wc -l < "$cur6_match")
        [[ -f "${STATE_DIR}/last-applied-v6.txt" ]] && v6_cache=$(wc -l < "${STATE_DIR}/last-applied-v6.txt")
        echo "IPv6: table=${ROUTE_TABLE_V6} dev=${OUTGOING_DEV_V6} gw=${NEXT_HOP_V6:-direct} kernel=${v6_cur} (matching=${v6_match}) cache=${v6_cache}"
        echo "  upstream: ${UPSTREAM_URL_V6}"
        [[ -f "${STATE_DIR}/etag-v6" ]] && echo "  etag: $(cat "${STATE_DIR}/etag-v6")"
    else
        echo "IPv6: disabled"
    fi
    exit 0
}

sync_family() {
    local family="$1"
    local url="$2"
    local table="$3"
    local gw="$4"
    local dev="$5"
    local min_count="$6"
    local cache_file="$7"
    local etag_file="$8"

    local ip_flag="-4"
    local label="IPv4"
    if [[ "$family" == "v6" ]]; then
        ip_flag="-6"
        label="IPv6"
    fi

    local work="${TMPDIR_WORK}/${family}"
    mkdir -p "$work"

    local current_all="${work}/current_all.txt"
    local current_match="${work}/current_match.txt"
    read_current_routes "$family" "$table" "$gw" "$dev" "$current_all" "$current_match"

    local current_count current_match_count
    current_count=$(wc -l < "$current_all")
    current_match_count=$(wc -l < "$current_match")

    # Fetch upstream (conditional ETag only when table is populated, matches gw/dev, and not forced)
    local raw_file="${work}/upstream_raw.txt"
    local hdr_file="${work}/upstream_headers.txt"
    local use_etag=false
    local -a curl_args=(
        -sSL
        --max-time "$CURL_TIMEOUT"
        --retry "$CURL_RETRIES"
        -D "$hdr_file"
        -o "$raw_file"
        -w '%{http_code}'
    )

    if [[ "$DRY_RUN" == false && "$FORCE" == false && "$current_count" -gt 0 \
          && "$current_count" -eq "$current_match_count" && -s "$etag_file" ]]; then
        local saved_etag
        saved_etag="$(cat "$etag_file")"
        if [[ -n "$saved_etag" ]]; then
            curl_args+=(-H "If-None-Match: ${saved_etag}")
            use_etag=true
        fi
    fi

    local http_code="000"
    local fetch_ok=true
    if ! http_code="$(curl "${curl_args[@]}" "$url")"; then
        fetch_ok=false
    elif [[ "$http_code" != "200" && "$http_code" != "304" ]]; then
        fetch_ok=false
    fi

    if [[ "$fetch_ok" == true && "$http_code" == "304" && "$use_etag" == true ]]; then
        log_info "[${label}] Upstream unchanged (HTTP 304 Not Modified). Table has ${current_count} routes."
        if [[ "$family" == "v4" ]]; then
            FINAL_V4_COUNT="$current_count"
        else
            FINAL_V6_COUNT="$current_count"
        fi
        return 0
    fi

    local from_cache=false
    if [[ "$fetch_ok" == false ]]; then
        if [[ "$ENABLE_CACHE_FALLBACK" == true && "$current_count" -eq 0 && -s "$cache_file" ]]; then
            log_warn "[${label}] Fetch failed (HTTP ${http_code}) and kernel table is empty — falling back to cache ${cache_file}"
            cp "$cache_file" "$raw_file"
            from_cache=true
        else
            die "[${label}] Failed to fetch upstream route list from ${url} (HTTP ${http_code})"
        fi
    fi

    local header_count=""
    if head -5 "$raw_file" | grep -q '^# Total routes:'; then
        header_count="$(head -5 "$raw_file" | grep '^# Total routes:' | sed 's/[^0-9]//g')"
    fi

    # Validate & filter CIDRs with true interval-overlap guard
    local clean_file="${work}/routes_clean.txt"
    local reject_file="${work}/routes_rejected.txt"
    local excluded_file="${work}/routes_excluded.txt"
    local invalid_file="${work}/routes_invalid.txt"

    if [[ "$family" == "v4" ]]; then
        filter_ipv4_cidrs "$raw_file" "$clean_file" "$reject_file" "$excluded_file" "$invalid_file" "$EXCLUDE_CIDRS"
    else
        filter_ipv6_cidrs "$raw_file" "$clean_file" "$reject_file" "$excluded_file" "$invalid_file" "$EXCLUDE_CIDRS"
    fi

    if [[ -s "$invalid_file" ]]; then
        local bad_count
        bad_count=$(wc -l < "$invalid_file")
        log_err "[${label}] Upstream contains ${bad_count} malformed line(s). First 5:"
        head -5 "$invalid_file" | while IFS= read -r line; do
            log_err "  >> $line"
        done
        die "[${label}] Aborting — upstream data is corrupted."
    fi

    local clean_raw_count rejected_count excluded_count fetched_count
    clean_raw_count=$(wc -l < "$clean_file")
    rejected_count=$(wc -l < "$reject_file")
    excluded_count=$(wc -l < "$excluded_file")
    fetched_count=$(( clean_raw_count + rejected_count + excluded_count ))

    if [[ "$fetched_count" -lt "$min_count" ]]; then
        die "[${label}] Upstream has only ${fetched_count} routes (minimum: ${min_count}). Aborting to protect table ${table}."
    fi

    if [[ -n "$header_count" && "$header_count" != "$fetched_count" ]]; then
        log_warn "[${label}] Header claims ${header_count} routes but parsed ${fetched_count} — possible truncation."
    fi

    if [[ "$rejected_count" -gt 0 ]]; then
        log_warn "[${label}] Filtered out ${rejected_count} private/reserved CIDR(s):"
        head -20 "$reject_file" | while IFS= read -r cidr; do
            log_warn "  REJECTED: $cidr"
        done
    fi

    if [[ "$excluded_count" -gt 0 ]]; then
        log_info "[${label}] Excluded ${excluded_count} CIDR(s) matching EXCLUDE_CIDRS"
    fi

    if [[ "$rejected_count" -gt "$MAX_PRIVATE_CIDRS" ]]; then
        die "[${label}] Too many private/reserved CIDRs (${rejected_count} > ${MAX_PRIVATE_CIDRS}). Aborting."
    fi

    local desired_file="${work}/desired_sorted.txt"
    sort -u "$clean_file" > "$desired_file"
    local desired_count
    desired_count=$(wc -l < "$desired_file")

    if [[ "$desired_count" -lt "$min_count" ]]; then
        die "[${label}] Only ${desired_count} clean routes remain after filtering (minimum: ${min_count}). Aborting."
    fi

    log_info "[${label}] Fetched ${fetched_count} routes -> ${desired_count} clean (${rejected_count} rejected, ${excluded_count} excluded)"

    # Relative drift guardrail (when table already populated and not --force)
    if [[ "$current_count" -gt 0 && "$MAX_CHANGE_PCT" -gt 0 && "$FORCE" == false ]]; then
        local delta delta_abs
        delta=$(( desired_count - current_count ))
        delta_abs=${delta#-}
        if (( delta_abs * 100 > current_count * MAX_CHANGE_PCT )); then
            local pct
            pct=$(( delta_abs * 100 / current_count ))
            die "[${label}] Route count changed by ~${pct}% (${current_count} -> ${desired_count}, limit ${MAX_CHANGE_PCT}%). Re-run with --force if intentional."
        fi
    fi

    # Diff: replace missing or mismatched gw/dev routes first; delete stale routes after
    local to_add_file="${work}/to_add.txt"
    local to_del_file="${work}/to_del.txt"

    comm -13 "$current_match" "$desired_file" > "$to_add_file"
    comm -23 "$current_all" "$desired_file" > "$to_del_file"

    local add_count del_count unchanged_count
    add_count=$(wc -l < "$to_add_file")
    del_count=$(wc -l < "$to_del_file")
    unchanged_count=$(( desired_count - add_count ))

    log_info "[${label}] Diff: +${add_count} -${del_count} =${unchanged_count} (current: ${current_count}, desired: ${desired_count})"

    if [[ "$add_count" -eq 0 && "$del_count" -eq 0 ]]; then
        log_info "[${label}] No changes needed. Table ${table} is in sync."
        if [[ "$DRY_RUN" == false && "$from_cache" == false && -f "$hdr_file" ]]; then
            local new_etag
            new_etag="$(awk 'tolower($1)=="etag:" {sub(/\r$/, "", $2); print $2; exit}' "$hdr_file")"
            [[ -n "$new_etag" ]] && printf '%s\n' "$new_etag" > "$etag_file"
        fi
        if [[ "$family" == "v4" ]]; then
            FINAL_V4_COUNT="$current_count"
        else
            FINAL_V6_COUNT="$current_count"
        fi
        return 0
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "[${label}] [DRY RUN] Would replace ${add_count} routes and delete ${del_count} routes in table ${table}."
        if [[ "$add_count" -gt 0 ]]; then
            log_info "[${label}] [DRY RUN] First 5 additions/updates:"
            head -5 "$to_add_file" | while IFS= read -r r; do log_info "  + $r"; done
        fi
        if [[ "$del_count" -gt 0 ]]; then
            log_info "[${label}] [DRY RUN] First 5 deletions:"
            head -5 "$to_del_file" | while IFS= read -r r; do log_info "  - $r"; done
        fi
        return 0
    fi

    # Phase 5: Make-before-Break apply via ip -batch (replace new/updated first, then delete stale)
    local start_sec=$SECONDS
    local errors=0

    if [[ "$add_count" -gt 0 ]]; then
        local batch_add="${work}/batch_add.txt"
        if [[ -n "$gw" ]]; then
            awk -v gw="$gw" -v dev="$dev" -v tbl="$table" -v proto="$PROTO" \
                '{printf "route replace %s via %s dev %s table %s proto %s\n", $1, gw, dev, tbl, proto}' \
                "$to_add_file" > "$batch_add"
        else
            awk -v dev="$dev" -v tbl="$table" -v proto="$PROTO" \
                '{printf "route replace %s dev %s table %s proto %s\n", $1, dev, tbl, proto}' \
                "$to_add_file" > "$batch_add"
        fi

        local add_errors="${work}/add_errors.txt"
        if ! ip "$ip_flag" -force -batch "$batch_add" 2>"$add_errors"; then
            local err_count
            err_count=$(wc -l < "$add_errors")
            log_warn "[${label}] Some additions/updates failed (${err_count} error lines). First 5:"
            head -5 "$add_errors" | while IFS= read -r line; do log_warn "  $line"; done
            errors=$(( errors + err_count ))
        fi
        log_info "[${label}] Replaced ${add_count} routes"
    fi

    if [[ "$del_count" -gt 0 ]]; then
        local batch_del="${work}/batch_del.txt"
        awk -v tbl="$table" -v proto="$PROTO" \
            '{printf "route del %s table %s proto %s\n", $1, tbl, proto}' \
            "$to_del_file" > "$batch_del"

        local del_errors="${work}/del_errors.txt"
        if ! ip "$ip_flag" -force -batch "$batch_del" 2>"$del_errors"; then
            local err_count
            err_count=$(wc -l < "$del_errors")
            log_warn "[${label}] Some deletions failed (${err_count} error lines). First 5:"
            head -5 "$del_errors" | while IFS= read -r line; do log_warn "  $line"; done
            errors=$(( errors + err_count ))
        fi
        log_info "[${label}] Deleted ${del_count} routes"
    fi

    local elapsed=$(( SECONDS - start_sec ))

    # Phase 6: Post-apply verification & state persistence
    local post_all="${work}/post_all.txt"
    local post_match="${work}/post_match.txt"
    read_current_routes "$family" "$table" "$gw" "$dev" "$post_all" "$post_match"
    local final_count
    final_count=$(wc -l < "$post_all")

    local drift drift_abs threshold
    drift=$(( final_count - desired_count ))
    drift_abs=${drift#-}
    threshold=$(( desired_count / 100 ))
    [[ "$threshold" -lt 1 ]] && threshold=1

    if [[ "$drift_abs" -gt "$threshold" ]]; then
        log_warn "[${label}] Post-apply drift: table ${table} has ${final_count} routes, expected ${desired_count} (delta: ${drift})"
    fi

    if [[ "$from_cache" == false ]]; then
        cp "$desired_file" "$cache_file"
        if [[ -f "$hdr_file" ]]; then
            local new_etag
            new_etag="$(awk 'tolower($1)=="etag:" {sub(/\r$/, "", $2); print $2; exit}' "$hdr_file")"
            [[ -n "$new_etag" ]] && printf '%s\n' "$new_etag" > "$etag_file"
        fi
    fi

    if [[ "$family" == "v4" ]]; then
        FINAL_V4_COUNT="$final_count"
    else
        FINAL_V6_COUNT="$final_count"
    fi
    TOTAL_ERRORS=$(( TOTAL_ERRORS + errors ))

    if [[ "$errors" -gt 0 ]]; then
        log_warn "[${label}] Completed with ${errors} error(s) in ${elapsed}s. Table ${table}: ${final_count} routes (+${add_count} -${del_count})"
    else
        log_info "[${label}] Sync complete in ${elapsed}s. Table ${table}: ${final_count} routes (+${add_count} -${del_count})"
    fi
}

# ---------------------------------------------------------------------------
# Main execution
# ---------------------------------------------------------------------------
if [[ "$SHOW_STATUS" == true ]]; then
    show_status_report
fi

TMPDIR_WORK="$(mktemp -d /tmp/dobby-routes-loader.XXXXXX)"
mkdir -p "$STATE_DIR"

exec 9>"$LOCK_FILE"
if ! flock -n "$LOCK_FD"; then
    log_info "Another instance is already running. Exiting."
    exit 0
fi

log_info "Starting dobby-routes-loader v${VERSION} (dry_run=${DRY_RUN}, force=${FORCE})"

sync_family \
    "v4" \
    "$UPSTREAM_URL" \
    "$ROUTE_TABLE" \
    "$NEXT_HOP" \
    "$OUTGOING_DEV" \
    "$MIN_ROUTE_COUNT" \
    "${STATE_DIR}/last-applied.txt" \
    "${STATE_DIR}/etag-v4"

if [[ -n "$UPSTREAM_URL_V6" ]]; then
    sync_family \
        "v6" \
        "$UPSTREAM_URL_V6" \
        "$ROUTE_TABLE_V6" \
        "$NEXT_HOP_V6" \
        "$OUTGOING_DEV_V6" \
        "$MIN_ROUTE_COUNT_V6" \
        "${STATE_DIR}/last-applied-v6.txt" \
        "${STATE_DIR}/etag-v6"
fi

if [[ "$DRY_RUN" == false ]]; then
    date -Iseconds > "${STATE_DIR}/last-run"
    write_prometheus_metrics
fi

if [[ "$TOTAL_ERRORS" -gt 0 ]]; then
    exit 1
fi
exit 0
