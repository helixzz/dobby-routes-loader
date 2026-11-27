# AGENTS.md

## Project

VyOS route-loader (`v0.2.0`) that fetches non-China IPv4/IPv6 routes from `helixzz/dobby-routes` and incrementally syncs them into Linux kernel routing tables for BGP redistribution.

## Upstream Data

- Recommended IPv4 (BGP-minimized, lossless): `https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes_bgp_inverse.txt` (~8.1K routes)
- Full IPv4 complement: `https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes_inverse.txt` (~13.7K routes)
- Recommended IPv6 (optional, BGP-minimized, lossless): `https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes6_bgp_inverse.txt` (~1.3K routes)
- Full IPv6 complement: `https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes6_inverse.txt` (~16.2K routes)

## Key Technical Decisions

- **True CIDR interval-overlap guard**: IPv4 uses 32-bit `start..end` arithmetic in `awk` (18 IANA special-purpose ranges); IPv6 uses `python3` `ipaddress` (`2000::/3` minus 17 IANA special-purpose ranges). Supernets overlapping reserved space (e.g. `8.0.0.0/5`, `0.0.0.0/1`) are rejected.
- **Make-before-Break apply**: `ip route replace` runs before `ip route del` via `ip -force -batch` to avoid blackholes and extra BGP withdrawals.
- **Next-hop / device drift aware**: diffs against routes matching configured `gateway` and `dev`, normalizing `/32` and `/128` host routes; supports empty `NEXT_HOP` for direct P2P interfaces.
- **Resilience**: `If-None-Match` ETag 304 fast-path when kernel table is populated and matching; offline local cache fallback when fetch fails on an empty table (boot recovery); `MAX_CHANGE_PCT` relative drift guardrail with `--force` override.

## Verification

```bash
shellcheck dobby-routes-loader.sh tests/test_loader.sh
bash tests/test_loader.sh
```
