#!/bin/zsh
# vpngate-next.sh — disconnect and switch to the next good VPN Gate server
# that has not been used in the last 24 hours.
exec "${0:A:h}/vpngate-on.sh" --next "$@"
