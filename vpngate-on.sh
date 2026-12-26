#!/bin/zsh
# vpngate-on.sh — connect to a live VPN Gate server, cycling through good servers
# that have not been used in the last 24 hours.
#
# Quick use:
#   ~/vpngate-on.sh                  connect to the best unused good server
#   ~/vpngate-next.sh                switch to the next unused good server
#   ~/vpngate-on.sh --next Japan     switch, restricted to Japan
#   ~/vpngate-off.sh                 disconnect
#
# After connecting, the script loads a tiny page through the tunnel and rejects
# servers that fail or are slower than VPNGATE_MAX_LATENCY_MS (default 5000 ms).
# Successful servers are remembered in ~/.vpngate/history.tsv for 24 hours;
# failed servers are skipped for 24 hours too and are never retried in that window.

set -u

NEXT=0
RESET=0
COUNTRY=""

usage() {
  cat <<'EOF'
Usage: ~/vpngate-on.sh [--next] [--country <country>] [--reset-history]

  (no options)       Connect to the best good server not used in the last 24h.
                     If already connected, just show the current connection.
  -n, --next         Disconnect and switch to the next unused good server.
  --country <c>      Only use servers in a country (name or code, e.g. Japan or jp).
  --reset-history    Clear the used-server history and exit.
  -h, --help         Show this help.

Every server — successful or failed — is skipped for 24h. If no unused server
is left, the successful server used longest ago is reused; failed servers are
not retried during the 24h window. Use --reset-history to clear cooldowns.

Environment overrides:
  VPNGATE_MAX_LATENCY_MS=5000   max acceptable page-load latency in ms
  VPNGATE_CURL_MAX_TIME=8       curl timeout in seconds for the latency test
  VPNGATE_MAX_ATTEMPTS=5        max servers to try per run

Shortcut: ~/vpngate-next.sh  ==  ~/vpngate-on.sh --next
Stop:     ~/vpngate-off.sh
History:  ~/.vpngate/history.tsv
EOF
}

while (( $# > 0 )); do
  case "$1" in
    -n|--next)       NEXT=1; shift ;;
    --country)
      if (( $# < 2 )); then echo "--country needs a value" >&2; exit 2; fi
      COUNTRY="$2"; shift 2 ;;
    --country=*)     COUNTRY="${1#*=}"; shift ;;
    --reset-history) RESET=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    --)              shift; (( $# > 0 )) && COUNTRY="$1"; break ;;
    -*)              echo "Unknown option: $1 (try --help)" >&2; exit 2 ;;
    *)               COUNTRY="$1"; shift ;;
  esac
done

MAX_LATENCY_MS="${VPNGATE_MAX_LATENCY_MS:-5000}"
CURL_MAX_TIME="${VPNGATE_CURL_MAX_TIME:-8}"
MAX_ATTEMPTS="${VPNGATE_MAX_ATTEMPTS:-5}"
LATENCY_URL="${VPNGATE_LATENCY_URL:-https://www.gstatic.com/generate_204}"
REUSE_AFTER_SECS=86400
FAIL_COOLDOWN_SECS=86400

BREW_BIN="/opt/homebrew/bin/brew"
[[ -x "$BREW_BIN" ]] || BREW_BIN="$(command -v brew 2>/dev/null || true)"
if [[ -z "$BREW_BIN" || ! -x "$BREW_BIN" ]]; then
  echo "Homebrew not found." >&2
  exit 1
fi

BREW_PREFIX="$("$BREW_BIN" --prefix)"
VP="$BREW_PREFIX/bin/vpngate"
OPENVPN_SBIN="$("$BREW_BIN" --prefix openvpn 2>/dev/null)/sbin"
for f in "$VP" "$OPENVPN_SBIN/openvpn"; do
  if [[ ! -x "$f" ]]; then
    echo "Missing $f — run: brew install openvpn davegallant/public/vpngate" >&2
    exit 1
  fi
done

if [[ ! -x /usr/bin/python3 ]]; then
  echo "Missing /usr/bin/python3 — run: xcode-select --install" >&2
  exit 1
fi

VPN_PATH="$OPENVPN_SBIN:$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin"
vg() { sudo -n env PATH="$VPN_PATH" "$VP" "$@"; }

STATE_DIR="$HOME/.vpngate"
HISTORY="$STATE_DIR/history.tsv"
mkdir -p "$STATE_DIR"
[[ -f "$HISTORY" ]] || : > "$HISTORY"

if [[ "$RESET" -eq 1 ]]; then
  : > "$HISTORY"
  echo "Cleared VPN Gate history: $HISTORY"
  exit 0
fi

echo "== VPN Gate =="
sudo -v || { echo "Admin access is required." >&2; exit 1; }

# ---------------------------------------------------------------------------
# Already connected? (no --next => don't drop the tunnel, just show status)
# ---------------------------------------------------------------------------
STATUS_RAW="$(vg status 2>&1 || true)"
CURRENT_HOST=""
if printf '%s\n' "$STATUS_RAW" | grep -q '^Status:'; then
  CURRENT_HOST="$(printf '%s\n' "$STATUS_RAW" | awk '/^Server:/ {print $2; exit}')"
fi

if [[ "$NEXT" -eq 0 && -n "$CURRENT_HOST" ]]; then
  echo "VPN Gate is already connected:"
  printf '%s\n' "$STATUS_RAW"
  echo
  echo "To switch to the next unused good server:"
  echo "  ~/vpngate-next.sh"
  exit 0
fi

if [[ -n "$CURRENT_HOST" ]]; then
  echo "Disconnecting from $CURRENT_HOST..."
fi
vg disconnect >/dev/null 2>&1 || true

# OpenVPN needs the normal Wi-Fi/Ethernet default route. If another VPN
# (Cloudflare WARP, Urban VPN, etc.) still owns the default route, every
# attempt will stall in WAIT until vpngate's own 30s timeout; stop early
# instead of marking healthy servers as failed.
is_other_vpn_iface() {
  case "$1" in
    utun[0-9]*|tun[0-9]*|tap[0-9]*|ppp[0-9]*) return 0 ;;
    *) return 1 ;;
  esac
}
sleep 2
DEFAULT_IF="$(route -n get default 2>/dev/null | awk '/interface:/ {print $2; exit}')"
if [[ -n "$DEFAULT_IF" ]] && is_other_vpn_iface "$DEFAULT_IF"; then
  echo "Another VPN is controlling your default route (interface $DEFAULT_IF)." >&2
  echo "Quit Cloudflare WARP, Urban VPN, or any other VPN (and its kill switch)," >&2
  echo "confirm 'route -n get default' shows en0 (Wi-Fi/Ethernet), then run" >&2
  echo "~/vpngate-on.sh again. No servers were marked as failed." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Server list + candidate selection (24h history, quality tiers, LRU fallback)
# ---------------------------------------------------------------------------
ERRLOG="$(mktemp -t vpngate-list)"
CONNLOG="$(mktemp -t vpngate-connect)"
trap 'rm -f "$ERRLOG" "$CONNLOG"' EXIT

echo "Fetching VPN Gate server list..."
if [[ -n "$COUNTRY" ]]; then
  LIST_CSV="$(vg list --country "$COUNTRY" -o csv 2>"$ERRLOG")"
else
  LIST_CSV="$(vg list -o csv 2>"$ERRLOG")"
fi
if [[ -z "$LIST_CSV" ]]; then
  echo "  (cache unavailable, refreshing from vpngate.net...)"
  if [[ -n "$COUNTRY" ]]; then
    LIST_CSV="$(vg list --refresh --country "$COUNTRY" -o csv 2>"$ERRLOG")"
  else
    LIST_CSV="$(vg list --refresh -o csv 2>"$ERRLOG")"
  fi
fi
if [[ -z "$LIST_CSV" ]]; then
  echo "Could not fetch the VPN Gate server list." >&2
  tail -5 "$ERRLOG" >&2
  exit 1
fi

CANDIDATES="$(printf '%s\n' "$LIST_CSV" | /usr/bin/python3 -c '
import csv, math, sys, time

history_path = sys.argv[1]
current = sys.argv[2] if len(sys.argv) > 2 else ""
reuse_after = int(sys.argv[3])
fail_cooldown = int(sys.argv[4])
now = time.time()

last_ok = {}
last_fail = {}
try:
    with open(history_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            parts = line.rstrip("\n").split("\t")
            if len(parts) < 3:
                continue
            try:
                ts = float(parts[0])
            except ValueError:
                continue
            if not math.isfinite(ts):
                continue
            status, host = parts[1], parts[2].strip()
            if not host:
                continue
            if status == "ok":
                last_ok[host] = max(last_ok.get(host, 0.0), ts)
            elif status == "fail":
                last_fail[host] = max(last_fail.get(host, 0.0), ts)
except FileNotFoundError:
    pass

def is_recent(ts, window):
    # Treat timestamps in the future as recent too, so a clock change never
    # makes a failed server eligible again earlier than expected.
    return now - ts < window

used_recent = {h for h, ts in last_ok.items() if is_recent(ts, reuse_after)}
failed_recent = {h for h, ts in last_fail.items() if is_recent(ts, fail_cooldown)}

def tier(r):
    p, s = r["ping"], r["score"]
    if p <= 80 and s >= 500000:
        return 0
    if p <= 150 and s >= 200000:
        return 1
    if p <= 250 and s >= 50000:
        return 2
    return 3

def rank(r):
    return (tier(r), r["ping"], -r["score"])

def print_row(r):
    print("%s|%s|%s|%s|%s" % (r["host"], r["country"], r["ip"], r["ping"], r["score"]))

by_host = {}
for r in csv.DictReader(sys.stdin):
    host = (r.get("HostName") or "").strip()
    if not host:
        continue
    try:
        ping = int(float(r.get("Ping") or 0))
    except (TypeError, ValueError, OverflowError):
        ping = 0
    try:
        score = int(float(r.get("Score") or 0))
    except (TypeError, ValueError, OverflowError):
        score = 0
    if ping <= 0:
        ping = 9999
    row = {
        "host": host,
        "country": (r.get("CountryLong") or "").strip(),
        "ip": (r.get("IP") or "").strip(),
        "ping": ping,
        "score": score,
    }
    prev = by_host.get(host)
    if prev is None or rank(row) < rank(prev):
        by_host[host] = row

rows = list(by_host.values())
if not rows:
    sys.exit(0)

eligible = [r for r in rows if r["host"] != current] if current else list(rows)
if not eligible:
    eligible = list(rows)

unused = [r for r in eligible if r["host"] not in used_recent and r["host"] not in failed_recent]
unused.sort(key=rank)

if unused:
    for r in unused:
        print_row(r)
    sys.exit(0)

# Every eligible server was used and/or failed within its cooldown window.
# Never retry a recently failed server; only reuse a successful one, oldest first.
reuse_pool = [r for r in eligible if r["host"] in used_recent and r["host"] not in failed_recent]
if not reuse_pool:
    print("#COOLDOWN")
    sys.exit(0)

reuse_pool.sort(key=lambda r: (last_ok.get(r["host"], 0.0), rank(r)))
print("#REUSE")
for r in reuse_pool:
    print_row(r)
' "$HISTORY" "$CURRENT_HOST" "$REUSE_AFTER_SECS" "$FAIL_COOLDOWN_SECS")" || {
  echo "Could not evaluate the VPN Gate server list." >&2
  exit 1
}

REUSE_WARN=0
COOLDOWN_ONLY=0
FIRST_LINE="$(printf '%s\n' "$CANDIDATES" | head -1)"
case "$FIRST_LINE" in
  '#REUSE')
    REUSE_WARN=1
    CANDIDATES="$(printf '%s\n' "$CANDIDATES" | sed '1d')"
    ;;
  '#COOLDOWN')
    COOLDOWN_ONLY=1
    CANDIDATES=""
    ;;
esac

if [[ "$COOLDOWN_ONLY" -eq 1 ]]; then
  echo "No usable VPN Gate server left${COUNTRY:+ for country '$COUNTRY'}: every candidate was used or failed within the last 24h." >&2
  echo "Recently failed servers are never retried during that window." >&2
  echo "Wait for the cooldown to expire, or clear it with: ~/vpngate-on.sh --reset-history" >&2
  exit 1
fi

if [[ -z "$CANDIDATES" ]]; then
  echo "No VPN Gate servers available${COUNTRY:+ for country '$COUNTRY'}." >&2
  if [[ -s "$ERRLOG" ]]; then tail -5 "$ERRLOG" >&2; fi
  exit 1
fi

if [[ "$REUSE_WARN" -eq 1 ]]; then
  echo "Note: every good server was used in the last 24h — reusing the one used longest ago (recently failed servers are still skipped)."
fi

# ---------------------------------------------------------------------------
# Helpers: connect, measure page latency, record history
# ---------------------------------------------------------------------------
attempt_connect() {
  local host="$1" out="$2"
  # `vpngate connect -d <hostname>` is the documented daemon mode; vpngate
  # itself times out after 30s without CONNECTED and cleans up OpenVPN.
  sudo -n env PATH="$VPN_PATH" "$VP" connect -d "$host" >"$out" 2>&1
}

record_history() {
  local result="$1" host="$2" country="$3" ip="$4" ping="$5" score="$6" latency="${7:-0}"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(date +%s)" "$result" "$host" "$country" "$ip" "$ping" "$score" "$latency" >> "$HISTORY"
}

# ---------------------------------------------------------------------------
# Try candidates until one connects and passes the latency check
# ---------------------------------------------------------------------------
ATTEMPT=0
CONNECTED_HOST=""

while IFS='|' read -r host country ip ping score; do
  [[ -z "$host" ]] && continue
  if (( ATTEMPT >= MAX_ATTEMPTS )); then break; fi
  ATTEMPT=$((ATTEMPT + 1))

  echo
  echo "[$ATTEMPT/$MAX_ATTEMPTS] $host — $country ($ip), ping ${ping} ms, score $score"
  : > "$CONNLOG"

  # Refresh cached sudo credentials without prompting; an expired admin
  # timestamp is an environment problem and must not mark the server failed.
  if ! sudo -n -v 2>/dev/null; then
    echo "  -> admin authorization expired; stopping without marking this server as failed." >&2
    echo "     Re-run ~/vpngate-next.sh from Terminal to enter your password again." >&2
    exit 1
  fi

  if ! attempt_connect "$host" "$CONNLOG"; then
    echo "  -> could not connect; trying next server. Last log lines:"
    grep -v -E 'VERIFY|TLS: move_session|tls_multi_process' "$CONNLOG" 2>/dev/null | tail -5 | sed 's/^/     /'
    vg disconnect >/dev/null 2>&1 || true
    record_history fail "$host" "$country" "$ip" "$ping" "$score" 0
    continue
  fi

  LAT_RAW="$(curl -sS -o /dev/null --connect-timeout 4 --max-time "$CURL_MAX_TIME" \
    -w '%{http_code} %{time_total}' "$LATENCY_URL" 2>/dev/null)"
  CURL_RC=$?
  HTTP_CODE="${LAT_RAW%% *}"
  TIME_TOTAL="${LAT_RAW##* }"
  if (( CURL_RC != 0 )) || [[ -z "$LAT_RAW" || "$HTTP_CODE" == "$LAT_RAW" ]]; then
    HTTP_CODE="000"
    TIME_TOTAL="0"
  fi
  LATENCY_MS="$(printf '%s\n' "${TIME_TOTAL:-0}" | awk '{printf "%d", $1 * 1000 + 0.5}')"

  if [[ "$HTTP_CODE" == "000" || "$LATENCY_MS" -le 0 ]]; then
    echo "  -> connected, but latency test got no response within ${CURL_MAX_TIME}s; trying next server"
    vg disconnect >/dev/null 2>&1 || true
    record_history fail "$host" "$country" "$ip" "$ping" "$score" 0
    continue
  fi

  if [[ "$HTTP_CODE" != 2?? && "$HTTP_CODE" != 3?? ]]; then
    echo "  -> connected, but latency test returned HTTP $HTTP_CODE (${LATENCY_MS} ms); trying next server"
    vg disconnect >/dev/null 2>&1 || true
    record_history fail "$host" "$country" "$ip" "$ping" "$score" "$LATENCY_MS"
    continue
  fi

  if (( LATENCY_MS > MAX_LATENCY_MS )); then
    echo "  -> connected, but ${LATENCY_MS} ms is above the ${MAX_LATENCY_MS} ms limit; trying next server"
    vg disconnect >/dev/null 2>&1 || true
    record_history fail "$host" "$country" "$ip" "$ping" "$score" "$LATENCY_MS"
    continue
  fi

  echo "  -> tunnel up; page latency ${LATENCY_MS} ms (HTTP $HTTP_CODE)"
  CONNECTED_HOST="$host"
  record_history ok "$host" "$country" "$ip" "$ping" "$score" "$LATENCY_MS"
  break
done <<< "$CANDIDATES"

if [[ -z "$CONNECTED_HOST" ]]; then
  echo
  echo "VPN Gate could not connect to a working server among the $ATTEMPT tried." >&2
  echo "Each failed server is skipped for the next 24 hours. Make sure no other VPN" >&2
  echo "is running (including Cloudflare WARP, Urban VPN, and kill switches), then" >&2
  echo "run ~/vpngate-next.sh again." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Done — leave the tunnel connected
# ---------------------------------------------------------------------------
echo
echo "== VPN Gate is ON =="
vg status || true
sleep 2
echo
echo "Public IP now:"
curl -sS --max-time 15 https://ipinfo.io/json 2>&1
echo
echo "Next unused good server:  ~/vpngate-next.sh"
echo "Turn off:                 ~/vpngate-off.sh"
echo "History:                  $HISTORY"
