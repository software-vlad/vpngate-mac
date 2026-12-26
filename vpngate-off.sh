#!/bin/zsh
# vpngate-off.sh — disconnect VPN Gate and show your public IP again.

set -u

BREW_BIN="/opt/homebrew/bin/brew"
[[ -x "$BREW_BIN" ]] || BREW_BIN="$(command -v brew 2>/dev/null || true)"
if [[ -z "$BREW_BIN" || ! -x "$BREW_BIN" ]]; then
  echo "Homebrew not found." >&2
  exit 1
fi

BREW_PREFIX="$("$BREW_BIN" --prefix)"
VP="$BREW_PREFIX/bin/vpngate"
OPENVPN_SBIN="$("$BREW_BIN" --prefix openvpn 2>/dev/null)/sbin"
VPN_PATH="$OPENVPN_SBIN:$BREW_PREFIX/bin:/usr/bin:/bin:/usr/sbin:/sbin"
vg() { sudo env PATH="$VPN_PATH" "$VP" "$@"; }

echo "== VPN Gate: disconnect =="
sudo -v || exit 1
vg disconnect
sleep 2
vg status || true
echo
echo "Public IP now:"
curl -sS --max-time 15 https://ipinfo.io/json 2>&1
echo
echo "If your own VPN is normally on, turn it back on now."
