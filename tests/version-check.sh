#!/bin/bash
# scripts/version-check.sh says when the game outran the server.
#
# The newest dedicated server Re-Logic publishes (terraria.org's list) is the
# version players' clients run, and TShock follows it by weeks. In that gap
# a client of the new version cannot join, and nothing on this host is
# broken. The script compares what TShock says it serves (REST
# v2/server/status) with that list, and says "behind" with the newest TShock
# release when they differ. A server NEWER than the list is normal, and the
# answer is "current". It never reads silence as current.
#
# Fixtures stand in for the three places it asks:
#   TERRARIA_VERSION_STATUS_FILE   REST v2/server/status
#   TERRARIA_VERSION_NAMES_FILE    terraria.org/api/get/dedicated-servers-names
#   TERRARIA_VERSION_TSHOCK_FILE   GitHub's latest TShock release
# shellcheck disable=SC2015   # pass and fail always exit 0, so "A && pass || fail" is if-then-else here
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PASSED=0; FAILED=0
pass() { echo "  PASS: $1"; PASSED=$((PASSED+1)); }
fail() { echo "  FAIL: $1"; FAILED=$((FAILED+1)); }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
export TERRARIA_VERSION_STATUS_FILE="$T/status.json"
export TERRARIA_VERSION_NAMES_FILE="$T/names.json"
export TERRARIA_VERSION_TSHOCK_FILE="$T/tshock.json"
printf '{"tag_name": "v6.2.1"}\n' > "$TERRARIA_VERSION_TSHOCK_FILE"

status() { printf '{\n  "status": "200",\n  "serverversion": "%s",\n  "tshockversion": "6.2.1",\n  "playercount": 0\n}\n' "$1" > "$TERRARIA_VERSION_STATUS_FILE"; }
names() { printf '["terraria-server-%s.zip","terraria-server-%s.zip"]\n' "$1" "$1" > "$TERRARIA_VERSION_NAMES_FILE"; }

# run <expected rc> <expected state> <label>
run() {
  local want_rc=$1 want_state=$2 label=$3 out rc
  out="$(scripts/version-check.sh 2>"$T/err")"; rc=$?
  if [ "$rc" = "$want_rc" ] && grep -q "\"state\": \"$want_state\"" <<<"$out"; then
    pass "$label: rc $rc, $want_state"
  else
    fail "$label: wanted rc $want_rc and $want_state, got rc $rc: $out $(head -c 200 "$T/err")"
  fi
}

echo "=== what the server serves against what Re-Logic published ==="
echo
status 1.4.5.8;  names 1462;  run 1 behind  "clients of a newer version than the server"
status v1.4.5.8; names 1458;  run 0 current "the same version, with a leading v"
status 1.4.6.2;  names 1458;  run 0 current "a server newer than the list is normal"
status 1.4.5.8;  names 1458;  run 0 current "equal"

echo
echo "=== the newest TShock release is named when behind ==="
echo
status 1.4.5.8; names 1462
msg="$(scripts/version-check.sh 2>&1 >/dev/null)"
if grep -q 'v6.2.1' <<<"$msg"; then pass "names TShock's latest release"; else fail "does not name TShock's latest release"; fi

echo
echo "=== silence is never current ==="
echo
status 1.4.5.8; : > "$TERRARIA_VERSION_NAMES_FILE"
run 3 unknown "an empty list"
names 1462; printf '{"status": "200"}\n' > "$TERRARIA_VERSION_STATUS_FILE"
run 3 unknown "no serverversion in the status"
: > "$TERRARIA_VERSION_STATUS_FILE"
run 3 unknown "an empty status"

echo
echo "$PASSED passed, $FAILED failed"
[ "$FAILED" -eq 0 ]
