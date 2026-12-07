#!/bin/bash
# Has the game outrun the server?
#
#   scripts/version-check.sh
#   {"state": "current", "server": "1.4.5.8", "newest": "1.4.5.8", "tshock": "v6.2.1"}   exit 0
#   {"state": "behind",  "server": "1.4.5.8", "newest": "1.4.6.2", "tshock": "v6.2.1"}   exit 1
#   {"state": "unknown", ...}                                                            exit 3
#
# Re-Logic publishes a new dedicated server and players' clients update the
# same day; TShock follows by weeks, and until it does a client of the new
# version cannot join this server. Nothing here is broken then, and nothing
# on this host says so. This compares the version TShock says it serves (REST
# v2/server/status, from inside the container) with the newest zip in
# terraria.org's list of dedicated servers, and when the server is behind it
# prints, on stderr, the newest TShock release, which is the only place the
# fix comes from. This template pins TShock's own image and does not ship the
# vanilla server, so the answer is never to swap the server for the vanilla one.
#
# A server NEWER than the list is normal (a TShock that supports a version the
# list does not carry yet): that is "current". Silence is never "current": an
# empty list or no version in the status is "unknown", exit 3.
#
# Re-Logic's file names carry the version as digits, 1462 for 1.4.6.2, one
# digit per part; that holds while no part reaches 10.
#
#   TERRARIA_VERSION_STATUS_FILE   a file standing in for REST v2/server/status
#   TERRARIA_VERSION_NAMES_FILE    a file standing in for terraria.org's list
#   TERRARIA_VERSION_TSHOCK_FILE   a file standing in for GitHub's latest TShock release
#
# Read whole before it runs: one brace group, ending in exit (scripts/guard.sh,
# "READ WHOLE BEFORE IT RUNS", says why).
{
set -uo pipefail
cd "$(dirname "$0")/.." || exit 3

unknown() { printf '{"state": "unknown", "server": null, "newest": null, "tshock": null}\n'; exit 3; }

if [ -n "${TERRARIA_VERSION_STATUS_FILE:-}" ]; then
  status="$(cat "$TERRARIA_VERSION_STATUS_FILE" 2>/dev/null)" || unknown
else
  status="$(scripts/rest.sh v2/server/status 2>/dev/null)" || unknown
fi
if [ -n "${TERRARIA_VERSION_NAMES_FILE:-}" ]; then
  names="$(cat "$TERRARIA_VERSION_NAMES_FILE" 2>/dev/null)" || unknown
else
  names="$(curl -fsS --max-time 20 https://terraria.org/api/get/dedicated-servers-names 2>/dev/null)" || unknown
fi
if [ -n "${TERRARIA_VERSION_TSHOCK_FILE:-}" ]; then
  release="$(cat "$TERRARIA_VERSION_TSHOCK_FILE" 2>/dev/null)" || release=""
else
  release="$(curl -fsS --max-time 20 https://api.github.com/repos/Pryaxis/TShock/releases/latest 2>/dev/null)" || release=""
fi

server="$(sed -nE 's/.*"serverversion": *"v?([0-9]+(\.[0-9]+)+)".*/\1/p' <<<"$status" | head -1)"
digits="$(grep -oE 'terraria-server-[0-9]+\.zip' <<<"$names" | grep -oE '[0-9]+' | sort -n | tail -1)"
tshock="$(sed -nE 's/.*"tag_name": *"([^"]+)".*/\1/p' <<<"$release" | head -1)"
[ -n "$server" ] && [ -n "$digits" ] || unknown

newest="$(sed -E 's/./&./g; s/\.$//' <<<"$digits")"
# A version as one comparable number: four parts, each padded to three digits.
key() { IFS=. read -r a b c d _ <<<"$1"; printf '%03d%03d%03d%03d' "${a:-0}" "${b:-0}" "${c:-0}" "${d:-0}"; }
state=current
[ "$(key "$server")" -ge "$(key "$newest")" ] || state=behind

printf '{"state": "%s", "server": "%s", "newest": "%s", "tshock": "%s"}\n' "$state" "$server" "$newest" "${tshock:-unknown}"
if [ "$state" = behind ]; then
  echo "clients of $newest cannot join a server on $server. The newest TShock release is ${tshock:-unknown} (https://github.com/Pryaxis/TShock/releases); its notes say which Terraria version it serves. Until a release serves $newest, a player on the new client cannot join." >&2
  exit 1
fi
exit 0
}
