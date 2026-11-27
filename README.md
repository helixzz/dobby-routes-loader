# dobby-routes-loader

Bash script that fetches non-China IPv4/IPv6 routes from [dobby-routes](https://github.com/helixzz/dobby-routes) and incrementally syncs them into Linux kernel routing tables for BGP redistribution on VyOS routers.

## Why

If you run a VyOS router that peers via BGP and need to route non-China traffic through a specific gateway, this script keeps your routing table in sync with a 6-hourly updated upstream list — without flushing the table, blackholing traffic during re-aggregation, or leaking private/reserved space into BGP.

## How it works

```
Fetch (ETag / cache fallback) ──► Interval-overlap guard ──► Drift & gw/dev diff ──► Make-before-Break batch apply
```

1. **Fetch** — downloads routes with `If-None-Match` ETag caching (`304 Not Modified` skips work); falls back to local cache if the kernel table is empty after a reboot while upstream is unreachable
2. **Validate & Guard** — true 32-bit IPv4 / 128-bit IPv6 interval-overlap guard rejects private, reserved, multicast, documentation, `/0`, and supernets overlapping reserved ranges (e.g. `8.0.0.0/5`), plus optional `EXCLUDE_CIDRS`
3. **Drift Gate** — aborts if route counts drop below `MIN_ROUTE_COUNT` or shift by more than `MAX_CHANGE_PCT`% (override with `--force`)
4. **Diff** — reads current kernel table via `ip -json` + `jq` (with `awk` fallback), normalizes `/32` & `/128`, and detects `NEXT_HOP` / `OUTGOING_DEV` changes
5. **Apply (Make-before-Break)** — runs `ip route replace` before `ip route del` via `ip -force -batch`
6. **Verify & Observe** — verifies post-apply count, persists cache/ETag, and optionally writes Prometheus textfile metrics

## Quick start

```bash
git clone https://github.com/helixzz/dobby-routes-loader.git
cd dobby-routes-loader
vi dobby-routes-loader.conf

# Preview changes without modifying kernel tables
bash dobby-routes-loader.sh --dry-run

# Inspect current table and cache state
bash dobby-routes-loader.sh --status

# Apply (pass --force when intentionally migrating between full and BGP-minimized lists)
sudo bash dobby-routes-loader.sh --force
```

## Usage

```
dobby-routes-loader.sh [OPTIONS]

Options:
  --help          Show help and VyOS deployment instructions
  --dry-run       Fetch, validate, diff — but do not modify routing tables
  --force         Bypass ETag 304 cache skip and MAX_CHANGE_PCT drift guardrail
  --status        Show current routing table, cache, and last-run status (read-only)
  --config PATH   Path to config file (default: ./dobby-routes-loader.conf)
```

## Configuration

All settings live in `dobby-routes-loader.conf` (100% compatible with v0.1.0 configs):

| Variable | Default | Description |
|---|---|---|
| `UPSTREAM_URL` | `cn_routes_bgp_inverse.txt` | Upstream IPv4 CIDR list URL |
| `ROUTE_TABLE` | `111` | Kernel routing table number |
| `NEXT_HOP` | `192.0.2.1` | Next-hop gateway (empty for direct P2P interfaces like `wg0`) |
| `OUTGOING_DEV` | `eth0` | Outgoing interface |
| `PROTO` | `static` | Protocol tag isolating managed routes |
| `STATE_DIR` | `/config/user-data/dobby-routes-loader` | Persistent state/cache directory |
| `MIN_ROUTE_COUNT` | `1000` | Abort if upstream has fewer IPv4 routes |
| `MAX_PRIVATE_CIDRS` | `10` | Abort if more than N reserved CIDRs found |
| `MAX_CHANGE_PCT` | `30` | Abort if route count shifts by >N% (0 disables; `--force` overrides) |
| `EXCLUDE_CIDRS` | `""` | Optional space/comma-separated CIDRs to exclude locally |
| `ENABLE_CACHE_FALLBACK` | `true` | Restore from local cache if fetch fails and kernel table is empty |
| `PROM_TEXTFILE` | `""` | Optional Prometheus `.prom` metrics output path |
| `UPSTREAM_URL_V6` | `""` | Optional IPv6 CIDR list URL (e.g. `cn_routes6_bgp_inverse.txt`) |
| `ROUTE_TABLE_V6` | `$ROUTE_TABLE` | Optional IPv6 routing table number |
| `NEXT_HOP_V6` | `""` | Optional IPv6 next-hop gateway |
| `OUTGOING_DEV_V6` | `$OUTGOING_DEV` | Optional IPv6 outgoing interface |
| `MIN_ROUTE_COUNT_V6` | `500` | Minimum acceptable IPv6 route count |

## Testing

```bash
shellcheck dobby-routes-loader.sh tests/test_loader.sh
bash tests/test_loader.sh
```

## License

[Apache-2.0](LICENSE)
