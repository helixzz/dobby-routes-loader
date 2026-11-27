# VyOS Deployment Guide for dobby-routes-loader

## Prerequisites

- VyOS **1.4.2 or later** (for working `redistribute table` / `redistribute table-direct` in BGP)
- Network connectivity to `raw.githubusercontent.com`
- BGP peering already configured

## Installation

```bash
scp dobby-routes-loader.sh dobby-routes-loader.conf vyos@router:/config/scripts/
ssh vyos@router chmod +x /config/scripts/dobby-routes-loader.sh
```

## Configuration

Edit `/config/scripts/dobby-routes-loader.conf`:

```bash
# Lossless BGP-minimized IPv4 list (~8.1K routes, 41% smaller than full complement)
UPSTREAM_URL="https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes_bgp_inverse.txt"
NEXT_HOP="192.0.2.1"
OUTGOING_DEV="eth0"
ROUTE_TABLE=111

# Optional IPv6 (uncomment when IPv6 upstream is configured)
# UPSTREAM_URL_V6="https://raw.githubusercontent.com/helixzz/dobby-routes/data/cn_routes6_bgp_inverse.txt"
# NEXT_HOP_V6="2001:db8::1"
# OUTGOING_DEV_V6="eth0"
```

## VyOS Task Scheduler

`dobby-routes` checks upstream every 6 hours at `:17` UTC. Schedule the loader shortly after (e.g. `:30` every 6 hours):

```
configure
set system task-scheduler task dobby crontab-spec '30 */6 * * *'
set system task-scheduler task dobby executable path '/config/scripts/dobby-routes-loader.sh'
commit
save
```

## Boot Persistence

```bash
echo '/config/scripts/dobby-routes-loader.sh' >> /config/scripts/vyos-postconfig-bootup.script
```

If upstream is not yet reachable right after boot, `ENABLE_CACHE_FALLBACK=true` automatically restores `/config/user-data/dobby-routes-loader/last-applied.txt`.

## Manual Operations

```bash
# Check current state (read-only)
/config/scripts/dobby-routes-loader.sh --status

# Preview changes without modifying tables
/config/scripts/dobby-routes-loader.sh --dry-run

# First migration from cn_routes_inverse.txt (~13.7K) -> cn_routes_bgp_inverse.txt (~8.1K)
sudo /config/scripts/dobby-routes-loader.sh --force

# Check logs
journalctl -t dobby-routes-loader --since today
```
