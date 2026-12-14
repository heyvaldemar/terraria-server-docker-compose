#!/bin/bash
# Has the game outrun the server?
#
#   scripts/version-check.sh
#   {"state": "current", "server": "1.4.5.8", "newest": "1.4.5.8", "tshock": "v6.2.1", "tshock_terraria": "1.4.5.8"}   exit 0
#   {"state": "behind",  "server": "1.4.5.8", "newest": "1.4.6.2", "tshock": "v6.2.1", "tshock_terraria": "1.4.5.8"}   exit 1
#   {"state": "list-unusable", ...}                                                                                   exit 4
#   {"state": "unknown", ...}                                                                                         exit 3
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
# The list is trusted only as far as it is read. It must be a JSON array of
# strings, and an element counts only when it is exactly
# terraria-server-<digits>.zip. A non-empty list with an element of any other
# form, or with no element of that form, is "list-unusable", exit 4: the list
# returned names that are not server files, so nothing was compared. The
# newest TShock release is still printed. An empty body, a body that is not
# an array of strings, an empty array and a failed request stay "unknown",
# exit 3. Exit codes: 0 current, 1 behind, 3 unknown, 4 list-unusable (not 2: bash exits 2 on its own errors).
#
# The second source is GitHub's latest TShock release. Its title reads
# "TShock 6.2.1 for Terraria 1.4.5.8"; the Terraria version is taken from that
# title alone and printed as "tshock_terraria", null when the title does not
# say. It is information only: it never decides current or behind.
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

unknown() { printf '{"state": "unknown", "server": null, "newest": null, "tshock": null, "tshock_terraria": null}\n'; exit 3; }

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
tshock="$(sed -nE 's/.*"tag_name": *"([^"]+)".*/\1/p' <<<"$release" | head -1)"
tshock_terraria="$(sed -nE 's/.*"name": *"[^"]*for Terraria v?([0-9]+(\.[0-9]+){3})[^"]*".*/\1/p' <<<"$release" | head -1)"

# The list: a JSON array of strings, or nothing usable at all.
flat="$(tr -d '\r\n' <<<"$names")"
str='"([^"\\]|\\.)*"'
ws='[[:space:]]*'
array="^${ws}\\[${ws}(${str}(${ws},${ws}${str})*)?${ws}\\]${ws}\$"
[[ "$flat" =~ $array ]] || unknown
digits=""; bad=0; count=0
while IFS= read -r element; do
  count=$((count+1))
  element="${element#\"}"; element="${element%\"}"
  if [[ "$element" =~ ^terraria-server-([0-9]+)\.zip$ ]]; then
    digits="$(printf '%s\n%s\n' "$digits" "${BASH_REMATCH[1]}" | grep . | sort -n | tail -1)"
  else
    bad=$((bad+1))
  fi
done < <(grep -oE "$str" <<<"$flat")
[ "$count" -gt 0 ] || unknown

jstr() { if [ -n "$1" ]; then printf '"%s"' "$1"; else printf 'null'; fi; }

if [ "$bad" -gt 0 ] || [ -z "$digits" ]; then
  printf '{"state": "list-unusable", "server": %s, "newest": null, "tshock": "%s", "tshock_terraria": %s}\n' \
    "$(jstr "$server")" "${tshock:-unknown}" "$(jstr "$tshock_terraria")"
  echo "terraria.org's list returned names that are not server files, so nothing was compared. The newest TShock release is ${tshock:-unknown}, which names Terraria ${tshock_terraria:-no version} (https://github.com/Pryaxis/TShock/releases)." >&2
  exit 4
fi
[ -n "$server" ] || unknown

newest="$(sed -E 's/./&./g; s/\.$//' <<<"$digits")"
# A version as one comparable number: four parts, each padded to three digits.
key() { IFS=. read -r a b c d _ <<<"$1"; printf '%03d%03d%03d%03d' "${a:-0}" "${b:-0}" "${c:-0}" "${d:-0}"; }
state=current
[ "$(key "$server")" -ge "$(key "$newest")" ] || state=behind

printf '{"state": "%s", "server": "%s", "newest": "%s", "tshock": "%s", "tshock_terraria": %s}\n' "$state" "$server" "$newest" "${tshock:-unknown}" "$(jstr "$tshock_terraria")"
if [ "$state" = behind ]; then
  echo "clients of $newest cannot join a server on $server. The newest TShock release is ${tshock:-unknown} (https://github.com/Pryaxis/TShock/releases); its notes say which Terraria version it serves. Until a release serves $newest, a player on the new client cannot join." >&2
  exit 1
fi
exit 0
}
