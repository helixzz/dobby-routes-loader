# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [0.2.0] - 2026-11-27

### Added

- **Optional IPv6 dual-stack sync**: set `UPSTREAM_URL_V6` (e.g. `cn_routes6_bgp_inverse.txt`) along with optional `ROUTE_TABLE_V6`, `NEXT_HOP_V6`, `OUTGOING_DEV_V6`, and `MIN_ROUTE_COUNT_V6` to manage IPv6 routes alongside IPv4.
- **ETag conditional fetching (`If-None-Match`)**: skips re-parsing and diffing on `HTTP 304 Not Modified` when the kernel table is populated and matches configured next-hop/device.
- **Boot-time offline cache fallback (`ENABLE_CACHE_FALLBACK=true`)**: if upstream fetch fails while the kernel routing table is empty (such as immediately after reboot), falls back to `${STATE_DIR}/last-applied*.txt` through the full safety validator.
- **Relative route-count drift guardrail (`MAX_CHANGE_PCT=30`)**: aborts if the desired route count deviates more than `MAX_CHANGE_PCT`% from the current populated table; pass `--force` for intentional list migrations.
- **Custom exclusions (`EXCLUDE_CIDRS`)**: exclude local/special CIDRs (e.g. `11.0.0.0/8`) via interval overlap matching without tripping `MAX_PRIVATE_CIDRS`.
- **Direct point-to-point interface support**: `NEXT_HOP` (and `NEXT_HOP_V6`) may now be left empty for WireGuard or other P2P interfaces.
- **CLI flags `--force` and `--status`**, plus optional atomic Prometheus textfile metrics via `PROM_TEXTFILE`.
- **Offline test suite (`tests/test_loader.sh`) and GitHub Actions CI** running `shellcheck` and mocked end-to-end tests.

### Changed

- **Make-before-Break apply order**: executes `ip route replace` for new/updated prefixes before `ip route del` for stale prefixes, preventing brief traffic blackholes and unnecessary BGP withdrawals during prefix re-aggregation.
- **Default sample upstream URL** updated to `cn_routes_bgp_inverse.txt` (~8K lossless BGP-minimized IPv4 routes, 41% smaller than the full complement). Existing configs remain 100% compatible.
- **Cron recommendation** aligned to `30 */6 * * *` to run shortly after `dobby-routes`'s 6-hour schedule.

### Fixed

- **True 32-bit / 128-bit CIDR interval-overlap guard**: replaced octet-prefix checks that could be bypassed by supernets such as `8.0.0.0/5`, `172.0.0.0/11`, or `0.0.0.0/1`; added full 18-range IANA IPv4 and 17-range IANA IPv6 special-purpose registries plus strict octet/prefix validation and network normalization.
- **Host route `/32` & `/128` normalization**: normalizes bare host destinations returned by `ip route` so `/32` and `/128` prefixes do not churn on every run.
- **Next-hop & outgoing device drift detection**: changing `NEXT_HOP` or `OUTGOING_DEV` in config now triggers `ip route replace` across mismatched routes instead of falsely reporting `No changes needed`.

## [0.1.0] - 2026-04-17

### Added

- `dobby-routes-loader.sh` — main script implementing the full sync pipeline:
  fetch, validate, private CIDR guard, diff, batch apply, post-apply verification.
- `dobby-routes-loader.conf` — external config file for per-deployment settings
  (next-hop, table number, interface, thresholds).
- `examples/vyos-config.md` — VyOS deployment guide covering task-scheduler,
  boot persistence, BGP redistribution, and troubleshooting.
- `--dry-run` mode to preview changes without modifying the routing table.
- `--config PATH` option to use a non-default config file.
- `flock`-based concurrency guard to prevent overlapping runs.
- Private/reserved CIDR filter covering RFC 1918, CGNAT, loopback, link-local,
  TEST-NETs, benchmarking, multicast, and future-use ranges.
- Minimum route count safety gate to protect against truncated upstream data.
- `ip -batch -force` for bulk route operations instead of per-route shell loops.
- `ip -json` + `jq` for reliable kernel table reads, with `awk` fallback.
- `proto static` tagging to isolate managed routes from kernel/BGP entries.
- Post-apply drift detection with syslog warnings.
- State persistence (`last-applied.txt`, `last-run`) under a configurable directory.

[0.2.0]: https://github.com/helixzz/dobby-routes-loader/releases/tag/v0.2.0
[0.1.0]: https://github.com/helixzz/dobby-routes-loader/releases/tag/v0.1.0
