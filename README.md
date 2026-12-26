# VPN Gate scripts for macOS

Small set of zsh scripts for connecting this Mac to a **VPN Gate** public relay using
OpenVPN, with quick server cycling, a 24-hour "not used today" memory, and a
page-latency check before accepting a server.

VPN Gate does not publish a macOS app — its official client is Windows-only. These
scripts use the community [`vpngate`](https://github.com/davegallant/vpngate) CLI
and Homebrew's `openvpn` instead.

> **Not affiliated with VPN Gate or SoftEther.** VPN Gate relays are run by
> volunteers. Do not use them for banking, email, or anything sensitive.

---

## TL;DR

```bash
~/vpngate-on.sh        # connect to the best good server unused in the last 24h
~/vpngate-next.sh      # disconnect and switch to the next unused good server
~/vpngate-off.sh       # disconnect and return to your normal connection
curl -s https://ipinfo.io/json   # check current public IP / location
```

The first run asks for your Mac password (needed by OpenVPN to create the tunnel).

### Fresh clone setup

If you are installing from GitHub rather than using an existing copy:

```bash
brew install openvpn davegallant/public/vpngate
git clone https://github.com/software-vlad/vpngate-mac.git ~/vpngate-mac
ln -sfn ~/vpngate-mac/vpngate-on.sh ~/vpngate-on.sh
ln -sfn ~/vpngate-mac/vpngate-next.sh ~/vpngate-next.sh
ln -sfn ~/vpngate-mac/vpngate-off.sh ~/vpngate-off.sh
```

---

## Files

Everything lives in `~/vpngate-mac/`; short symlinks in your home folder point here.

| Path | Purpose |
| --- | --- |
| `~/vpngate-mac/vpngate-on.sh` | Connect (or show status if already connected). Accepts `--next`, `--country`, `--reset-history`. |
| `~/vpngate-mac/vpngate-next.sh` | Thin wrapper: `vpngate-on.sh --next` |
| `~/vpngate-mac/vpngate-off.sh` | Disconnect the VPN Gate tunnel, show status and your public IP. |
| `~/vpngate-mac/README.md` | This file. |
| `~/vpngate-on.sh`, `~/vpngate-next.sh`, `~/vpngate-off.sh` | Symlinks to the scripts above, so the short commands keep working. |
| `~/.vpngate/history.tsv` | Created on first use. Records successful and failed server attempts. |
| `~/.vpngate/cache/` | Server-list cache maintained by the `vpngate` CLI. |

---

## Requirements

- macOS with zsh (the default shell)
- [Homebrew](https://brew.sh/)
- `openvpn` and the `vpngate` CLI:

  ```bash
  brew install openvpn davegallant/public/vpngate
  ```

- `curl`, `awk`, and `/usr/bin/python3` (part of the Xcode Command Line Tools).
  If `/usr/bin/python3` is missing, run `xcode-select --install`.

This Mac currently has OpenVPN 2.7.10 and vpngate 0.9.1 installed; the CLI was
verified to fetch the live VPN Gate server list.

---

## Commands

```text
~/vpngate-on.sh [--next] [--country <country>] [--reset-history]
```

| Command | What it does |
| --- | --- |
| `~/vpngate-on.sh` | Not connected: disconnect any stale VPN Gate tunnel, pick the best good server not successfully used in the last 24h, connect, test latency, and leave it on. Already connected: print current VPN Gate status and exit (does **not** drop the tunnel). |
| `~/vpngate-next.sh` | Disconnect and switch to the next unused good server. Same as `~/vpngate-on.sh --next`. |
| `~/vpngate-on.sh --next` | Same as above. |
| `~/vpngate-on.sh --next Japan` | Rotate, but only use servers in Japan. Country names and codes both work (`Japan`, `jp`, `us`, `Germany`, …). |
| `~/vpngate-on.sh --country us` | Connect to the best unused server in the US. |
| `~/vpngate-on.sh --reset-history` | Clear `~/.vpngate/history.tsv` and exit. |
| `~/vpngate-off.sh` | Disconnect the background VPN Gate tunnel, show the current status and public IP. |
| `~/vpngate-on.sh --help` | Print usage and environment variables. |

### Examples

```bash
# Normal use
~/vpngate-on.sh
curl -s https://ipinfo.io/json

# Out of credits / need a different server quickly
~/vpngate-next.sh
curl -s https://ipinfo.io/json

# Only rotate among Japanese servers
~/vpngate-next.sh Japan

# Stricter latency requirement (2.5 seconds instead of 5)
VPNGATE_MAX_LATENCY_MS=2500 ~/vpngate-next.sh

# Start over with the 24h history
~/vpngate-on.sh --reset-history

# Stop when finished
~/vpngate-off.sh
```

---

## How a server is chosen

1. **Existing connection check.** `vpngate status` determines whether a background
   tunnel is already running. Without `--next`, an already-connected script
   prints the status and exits. With `--next` (or when disconnected), any old VPN
   Gate tunnel is stopped first.

2. **Server list.** The script asks the `vpngate` CLI for the live server list
   (`vpngate list -o csv`), using its cache when valid and refreshing from
   vpngate.net when the cache is missing. `--country` is passed through to that
   filter. The list fetch runs as root only so that the root-owned vpngate cache
   stays in sync with the later root `connect` call.

3. **History filtering.** Each hostname's latest successful connection time and
   latest failure time are read from `~/.vpngate/history.tsv`:

   - Successfully connected in the last **24 hours** → skipped.
   - Failed in the last **30 minutes** → skipped.
   - The server currently connected (the one being rotated away from) → skipped.
   - Everything else is eligible, even if it was used more than 24 hours ago.

4. **Quality tiers.** Eligible servers are sorted by tier, then lowest ping, then
   highest score:

   | Tier | Ping (from VPN Gate list) | Score | Meaning |
   | --- | --- | --- | --- |
   | 0 | ≤ 80 ms | ≥ 500,000 | preferred |
   | 1 | ≤ 150 ms | ≥ 200,000 | good |
   | 2 | ≤ 250 ms | ≥ 50,000 | acceptable |
   | 3 | anything else | any | last resort |

   Only usable pings are considered; a reported ping of `0` or a parse failure is
   treated as unknown (very high).

5. **All-used fallback.** If every eligible server was used in the last 24 hours,
   the script reuses the successful server used **longest ago** (LRU), preferring
   ones not recently failed, and prints a `Note: ... reusing ...` warning. This
   keeps `--next` usable instead of dead-ending.

6. **Connect loop (up to 5 servers).** For each candidate in order:

   - Connect in the background with a per-server time limit (**35 seconds** by
     default). A timeout is cleaned up with `vpngate disconnect`, recorded as a
     `fail`, and the next candidate is tried.
   - After the tunnel is up, load `https://www.gstatic.com/generate_204` through
     the VPN and measure total page-load time (`curl`'s `time_total`).
     - Hard timeout: **8 seconds** (`VPNGATE_CURL_MAX_TIME`)
     - Maximum accepted latency: **5000 ms** (`VPNGATE_MAX_LATENCY_MS`)
     - HTTP status must be `2xx` or `3xx`
   - If the request fails, returns an error status, or is too slow, the tunnel is
     disconnected, the server is recorded as `fail` (skipped for 30 minutes), and
     the next candidate is tried.

7. **Success.** The server is recorded as `ok`, the connection is left running in
   the background, and the script prints `vpngate status`, your new public IP
   from `https://ipinfo.io/json`, and the next commands to run.

A typical successful switch takes about 15–30 seconds, depending on the server
and the VPN Gate list response. Worst case with all 5 candidates timing out is a
few minutes; lower `VPNGATE_CONNECT_TIMEOUT` or `VPNGATE_MAX_ATTEMPTS` if you want
a hard cap.

---

## Environment variables

| Variable | Default | Meaning |
| --- | --- | --- |
| `VPNGATE_MAX_LATENCY_MS` | `5000` | Reject a server if page-load latency is above this many milliseconds. |
| `VPNGATE_CURL_MAX_TIME` | `8` | `curl --max-time` in seconds for the latency test. |
| `VPNGATE_CONNECT_TIMEOUT` | `35` | Seconds to wait for each `vpngate connect -d` before killing it and trying the next candidate. |
| `VPNGATE_MAX_ATTEMPTS` | `5` | Maximum candidate servers to try per script run. |
| `VPNGATE_LATENCY_URL` | `https://www.gstatic.com/generate_204` | URL loaded through the tunnel for the latency test. |

Example:

```bash
VPNGATE_MAX_LATENCY_MS=3000 VPNGATE_MAX_ATTEMPTS=8 ~/vpngate-next.sh
```

---

## Checking the connection manually

```bash
# Current public IP, city, country, organisation
curl -s https://ipinfo.io/json

# Manual page-latency test (through whatever route is currently active)
curl -sS -o /dev/null --connect-timeout 4 --max-time 8 \
  -w 'http=%{http_code} time=%{time_total}s\n' \
  https://www.gstatic.com/generate_204
```

While connected, `~/vpngate-on.sh` with no arguments prints the `vpngate status`
output (status, server, uptime, PID) without disconnecting.

---

## History file

`~/.vpngate/history.tsv` is append-only tab-separated text. Each line has eight
columns:

| # | Column | Example | Notes |
| --- | --- | --- | --- |
| 1 | Unix timestamp | `1798255775` | Seconds since 1970-01-01 UTC. |
| 2 | Status | `ok` or `fail` | `ok` = connected and passed latency; `fail` = connect or latency check failed. |
| 3 | Host name | `vpn133034159` | VPN Gate server hostname. |
| 4 | Country | `Japan` | Full country name from the VPN Gate list. |
| 5 | IP address | `58.87.159.114` | Server IP from the VPN Gate list. |
| 6 | Ping (ms) | `1` | Ping reported by VPN Gate. |
| 7 | Score | `1232381` | VPN Gate server score. |
| 8 | Measured latency (ms) | `842` | Through-tunnel `time_total`; `0` if no measurement was possible. |

Only the newest `ok` and newest `fail` timestamp per host matter. Entries older
than 24 hours no longer block reuse (failures older than 30 minutes no longer
block reuse). Delete the file or run `~/vpngate-on.sh --reset-history` to start
fresh. The file is written only by you (not root).

---

## Troubleshooting

| Symptom | What to check |
| --- | --- |
| `sudo: a password is required` or no password prompt | Run the script in Terminal; it calls `sudo -v` once at the start. It cannot prompt inside a non-interactive environment. |
| `Missing .../openvpn` or `Missing .../vpngate` | Run `brew install openvpn davegallant/public/vpngate`. |
| Every server fails | Turn off your own VPN app completely, including its kill switch. Leftover tunnel routes from another VPN client will block or fight OpenVPN. Then run `~/vpngate-next.sh` again. |
| `Could not fetch the VPN Gate server list` | Check internet/DNS and try again. VPN Gate's API can be slow; the script retries with a forced refresh. |
| `No VPN Gate servers available for 'X'` | Try the country name or two-letter code (`Japan`, `jp`), or run without a country. |
| Server connects but page latency fails | The server is slow or blocking the probe. The script automatically tries the next one. To accept slower servers, raise `VPNGATE_MAX_LATENCY_MS` or `VPNGATE_CURL_MAX_TIME`. |
| `Note: every good server was used in the last 24h...` | All candidates are in the 24-hour history; it is reusing the oldest-used server. Use `--reset-history` only if you deliberately want to forget history. |
| Still shows the old IP/location | Run `~/vpngate-off.sh`, make sure your own VPN is off/on as intended, and check `curl -s https://ipinfo.io/json`. A running kill switch or another VPN can override routing/DNS. |
| Need to stop immediately | Run `~/vpngate-off.sh`. If the script itself is interrupted, run `vpngate-off.sh` to clean up the background daemon. |

Useful low-level commands (these need sudo because `vpngate` stores its daemon
state as root):

```bash
VP="$(brew --prefix)/bin/vpngate"
VPATH="$(brew --prefix openvpn)/sbin:$PATH"

sudo env PATH="$VPATH" "$VP" status
sudo env PATH="$VPATH" "$VP" logs -n 80
sudo env PATH="$VPATH" "$VP" disconnect
```

---

## Security and privacy

- VPN Gate relays are **volunteer-operated public proxies**. Their logging
  policies are not audited and can change; the VPN Gate list itself typically
  states a two-week logging policy for many relays.
- Use this only for casual location changes/testing. Avoid logging into banking,
  primary email, work accounts, or anything with valuable credentials while
  connected.
- The scripts call community software (`openvpn` from Homebrew and the
  `davegallant/vpngate` CLI). You can read both scripts in this folder before
  running them.
- The scripts modify system routes as root, as any OpenVPN client must. Keep the
  disconnect script handy.

---

## Uninstall / full cleanup

```bash
# 1. Make sure nothing is left connected
~/vpngate-off.sh

# 2. Remove the home-folder shortcuts and the project folder
rm -f ~/vpngate-on.sh ~/vpngate-next.sh ~/vpngate-off.sh
rm -rf ~/vpngate-mac

# 3. Remove runtime cache/history (optional)
rm -rf ~/.vpngate

# 4. Remove the packages (optional — only if you do not use them elsewhere)
brew uninstall vpngate openvpn
brew untap davegallant/public
```

`openvpn` and `vpngate` were installed only for these scripts on this Mac. If you
use `openvpn` for other connections, skip step 4.

---

## Notes / verification

- Scripts were checked with `zsh -n` for syntax.
- The ranking/history logic was tested offline with sample server lists covering:
  unused selection, 24h exclusion, 30-minute failure cooldown, current-server
  exclusion, quality-tier ordering, and all-used oldest-first fallback.
- A live VPN Gate connection depends on the volunteer servers currently being up
  and reachable from your network; the script tries up to five candidates
  automatically if one fails.
- Latency measured is total HTTPS request time through the tunnel to
  `gstatic.com/generate_204`, not ICMP ping. It includes DNS, TCP, TLS, and the
  tiny HTTP response, so it reflects real page-load responsiveness more closely
  than the VPN Gate list ping.
