#!/bin/bash
# The real server, from empty volumes, through this compose file.
#
# Terraria is small enough to run whole on a CI runner: the image is TShock's
# own, a small world generates in under a minute, and nothing is downloaded at
# start. So every claim the compose file and the scripts make is checked
# against the server itself, and the ones that say "without this, that" are
# checked both ways.
#
#   the process        uid 1000, no capabilities, no anonymous volume
#   the API            REST off the host, the token in no environment, no
#                      command line and no log, config.json mode 600
#   the settings       the password from .env, quote and backslash included
#   the slots          the cap and the reserve from .env in config.json, kept
#                      through a /reload, a /reload taking the cap from the
#                      file, and start.sh writing both back on a restart
#   the health check   red through a world generation, red for a frozen
#                      server, green again when it thaws
#   silent connections at TShock's own 8 + 20, 28 that open and say nothing
#                      close the game port; status says "Not accepting
#                      players" and the health check goes red while REST
#                      still answers; the guard waits, refuses to guess,
#                      leaves players be, stops at its daily cap, and
#                      otherwise restarts and proves the port is back. At
#                      this template's 10 + 245, 254 leave it listening and
#                      the 255th closes it
#   housekeeping       an empty server holding dead connections while it
#                      still listens: left alone while young, with players
#                      on, at the cap, or when any reading is unknown; and
#                      otherwise restarted quietly, the dead ones gone
#   moderation         a 60-minute ban on a server in Asia/Tokyo ends in 60
#                      minutes, and the same ban with a Z suffix does not;
#                      unban, kick of nobody, say, save
#   the way out        stop saves the world through start.sh, exit 0; the
#                      image's own entrypoint loses it, exit 143
#   backup, restore    the archive holds the world and the ban database,
#                      mode 600; a restore into fresh volumes brings back the
#                      same world with its bans, byte for byte; an archive
#                      without the database, or with another world's name,
#                      is refused and changes nothing
# shellcheck disable=SC2015   # pass and fail always exit 0, so "A && pass || fail" is if-then-else here
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

PASSED=0; FAILED=0
pass() { echo "  PASS: $1"; PASSED=$((PASSED+1)); }
fail() { echo "  FAIL: $1"; FAILED=$((FAILED+1)); }

RUN=$$
export COMPOSE_PROJECT_NAME="tr-e2e-$RUN"
export TERRARIA_VOLUME_PREFIX="tr-e2e-$RUN"
export TERRARIA_SERVER_PORT=17777
export TERRARIA_WORLD_SIZE=1
export TERRARIA_WORLD_NAME="CI World"
export TERRARIA_WORLD_FILE=ci-world
export TERRARIA_SERVER_TIMEZONE=Asia/Tokyo
export TERRARIA_SERVER_PASSWORD='pa"ss\word'
export TERRARIA_MAX_PLAYERS=10
export TERRARIA_BACKUP_DIR
TERRARIA_BACKUP_DIR="$(mktemp -d)"
F=terraria-server-docker-compose.yml
IMAGE=terraria-server-docker-compose:local
compose() { docker compose -f "$F" "$@"; }
cid() { compose ps -a -q terraria-server 2>/dev/null | head -1; }
health() { docker inspect -f '{{.State.Health.Status}}' "$(cid)" 2>/dev/null; }
wait_health() {  # status seconds
  for _ in $(seq 1 "$2"); do [ "$(health)" = "$1" ] && return 0; sleep 1; done
  return 1
}
volumes() { for v in tshock worlds plugins; do docker volume "$1" "$TERRARIA_VOLUME_PREFIX-$v" >/dev/null 2>&1; done; }
cleanup() {
  compose down --remove-orphans >/dev/null 2>&1
  docker compose -p "tr-e2e-$RUN-canary" -f "$TERRARIA_BACKUP_DIR/canary.yml" down -t 0 >/dev/null 2>&1
  COMPOSE_PROJECT_NAME="tr-e2e-$RUN-restored" TERRARIA_VOLUME_PREFIX="tr-e2e-$RUN-restored" docker compose -f "$F" down >/dev/null 2>&1
  docker rm -f "tr-e2e-$RUN-stock" >/dev/null 2>&1
  for p in "tr-e2e-$RUN" "tr-e2e-$RUN-restored" "tr-e2e-$RUN-stock"; do
    for v in tshock worlds plugins; do docker volume rm -f "$p-$v" >/dev/null 2>&1; done
  done
  rm -rf "$TERRARIA_BACKUP_DIR"
}
trap cleanup EXIT

# tests/secret-probe.sh: the join password, with a quote and a backslash in
# it, may not reach docker compose logs, TShock's logs, a command line in the
# container or the host's ps. It reaches compose from this script's
# environment, so the probe keeps that value (read from a file of its own)
# instead of planting one in .env.
export PROBE_PROJECT="$COMPOSE_PROJECT_NAME" PROBE_COMPOSE="$F" PROBE_EXPECT=TERRARIA_SERVER_PASSWORD PROBE_KEEP=TERRARIA_SERVER_PASSWORD
export PROBE_VALUES="$TERRARIA_BACKUP_DIR/probe.values" PROBE_ENV="$TERRARIA_BACKUP_DIR/probe.env"
( umask 077; printf 'TERRARIA_SERVER_PASSWORD=%s\n' "$TERRARIA_SERVER_PASSWORD" >"$PROBE_ENV" )
tests/secret-probe.sh plant >/dev/null || { echo "the probe could not take the password"; exit 1; }
# TShock's own logs are read here, as uid 1000: the probe reads game logs as
# root, and root in this container has no capabilities, so it cannot open a
# directory that belongs to uid 1000. The value is compared through a file,
# never printed.
probe() {  # label
  local out n lines
  if out="$(tests/secret-probe.sh check "$1" 2>&1)"; then pass "${out##*$'\n'}"; else fail "secret probe ($1): $(tr '\n' ' ' <<<"$out")"; fi
  n="$(docker exec -u 1000 "$(cid)" sh -c 'cat /tshock/logs/*.log' 2>/dev/null | grep -c -F -f <(cut -f2- "$PROBE_VALUES") || true)"
  lines="$(docker exec -u 1000 "$(cid)" sh -c 'cat /tshock/logs/*.log' 2>/dev/null | grep -c . || true)"
  [ "${lines:-0}" -gt 0 ] && [ "$n" = 0 ] && pass "($1) and not in TShock's own logs ($lines lines, read as uid 1000)" \
    || fail "($1) TShock's own logs: the password on ${n:-?} of ${lines:-0} lines"
}

echo "=== the first start, from empty volumes ==="
echo
volumes create
compose up -d --build --quiet-pull >/dev/null 2>&1 || { echo "the stack did not start"; compose logs --tail 50; exit 1; }
# Red, or still starting, for as long as the world is being generated.
# (Logs are read into a string and then searched: with pipefail, grep -q
# closing the pipe early fails the whole pipeline.)
seen_green_early=false
for _ in $(seq 1 300); do
  started="$(docker logs "$(cid)" 2>&1 | grep -c 'Server started')"
  h="$(health)"
  [ "$started" = 0 ] && [ "$h" = healthy ] && seen_green_early=true
  [ "$h" = healthy ] && break
  sleep 1
done
[ "$(health)" = healthy ] || { echo "the server never became healthy"; docker logs --tail 60 "$(cid)"; exit 1; }
$seen_green_early && fail "healthy while the world was still being generated" || pass "not healthy until the world was generated and the game listened"
probe "first start"

pid="$(docker exec "$(cid)" bash -c 'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" = TShock.Server ] && echo "${p#/proc/}"; done' | head -1)"
uid="$(docker exec "$(cid)" sh -c "sed -n 's/^Uid:\t\([0-9]*\).*/\1/p' /proc/$pid/status")"
cap="$(docker exec "$(cid)" sh -c "sed -n 's/^CapEff:\t//p' /proc/$pid/status")"
[ "$uid" = 1000 ] && pass "TShock runs as uid 1000" || fail "TShock runs as uid ${uid:-?}"
[ "$cap" = 0000000000000000 ] && pass "with no capabilities (CapEff $cap)" || fail "capabilities: CapEff ${cap:-?}"
anon="$(docker inspect -f '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}} {{end}}{{end}}' "$(cid)" | tr ' ' '\n' | grep -vcE "^($TERRARIA_VOLUME_PREFIX-(tshock|worlds|plugins))?$")"
[ "$anon" = 0 ] && pass "no anonymous volume: the image's three VOLUME paths are all named" || fail "$anon anonymous volume(s) attached"

echo
echo "=== the API, the token and the settings ==="
echo
if (exec 3<>/dev/tcp/127.0.0.1/7878) 2>/dev/null; then fail "something answers on the host's 7878"; else pass "REST is not reachable from the host"; fi
[ -z "$(docker port "$(cid)" 7878/tcp 2>/dev/null)" ] && pass "7878 is published nowhere" || fail "7878 is published: $(docker port "$(cid)" 7878/tcp)"
mode="$(docker exec "$(cid)" stat -c %a /tshock/config.json)"
[ "$mode" = 600 ] && pass "config.json is mode 600" || fail "config.json is mode $mode"
# The token is read and compared inside the container; it is never printed.
leak="$( { docker inspect "$(cid)"; docker logs "$(cid)" 2>&1; } | docker exec -i "$(cid)" bash -c '
  tok="$(grep -B1 "\"Username\": \"terraria-server-docker-compose\"" /tshock/config.json | head -1 | grep -oE "[0-9a-f]{48}")"
  [ ${#tok} = 48 ] || { echo notoken; exit; }
  grep -qF "$tok" && echo leaked || echo clean')"
[ "$leak" = clean ] && pass "a 48-character token, in neither docker inspect nor the log" || fail "token check: $leak"
grep -q "A password for this server was set in config.json and is being used" <<<"$(docker logs "$(cid)" 2>&1)" \
  && grep -q '"serverpassword": true' <<<"$(scripts/rest.sh status)" \
  && pass "the password from .env, quote and backslash included, is the server's" || fail "the password from .env was not taken"
st="$(scripts/status.sh)"
[ "$st" = '{"status": "Online", "players": 0, "max": 10, "world": "CI World"}' ] && pass "status: $st" || fail "status: $st"
# The version check reads the server's own version from here. Printed whole so
# the field names are the server's, not remembered ones.
vs="$(scripts/rest.sh v2/server/status 2>&1 | sed -E 's/("(serverpassword|password|token)": *)[^,]*/\1<redacted>/I')"
echo "  v2/server/status: $(tr -d '\n' <<<"$vs" | tr -s ' ' | head -c 600)"
grep -qE '"serverversion": *"v?[0-9]+(\.[0-9]+)+"' <<<"$vs" && pass "v2/server/status says which game version it serves" || fail "v2/server/status has no serverversion: $vs"

echo
echo "=== the slots ==="
echo
slots() { docker exec "$(cid)" sed -nE 's/^    "(MaxSlots|ReservedSlots)": ([0-9]+),?$/\1 \2/p' /tshock/config.json | tr '\n' ' '; }
max() { sed -nE 's/.*"max": ([0-9]+).*/\1/p' <<<"$(scripts/status.sh)"; }
reload() { scripts/rest.sh v3/server/rawcmd cmd=/reload >/dev/null 2>&1; }
[ "$(slots)" = "MaxSlots 10 ReservedSlots 245 " ] && grep -q "10 player slots and 245 reserved, 255 of Terraria's 255" <<<"$(docker logs "$(cid)" 2>&1)" \
  && pass "config.json: $(slots)from TERRARIA_MAX_PLAYERS=10 and the default reserve, 255 - 10" || fail "config.json: $(slots)"
reload && [ "$(max)" = 10 ] && pass "a /reload keeps the cap at 10: it is in the file" || fail "after a /reload the cap is $(max)"
# TShock's own numbers in the file, the way it writes them on a first start.
docker exec "$(cid)" sed -i -E 's/^(    "MaxSlots": )[0-9]+/\18/; s/^(    "ReservedSlots": )[0-9]+/\120/' /tshock/config.json
reload && [ "$(max)" = 8 ] && pass "with TShock's own 8 and 20 in the file, a /reload sets the cap to 8: the file is what counts" \
  || fail "with 8 and 20 in the file, a /reload left the cap at $(max)"

echo
echo "=== the health check: a frozen server ==="
echo
# TShock itself, not PID 1: that is start.sh, waiting for it.
docker exec "$(cid)" bash -c "kill -STOP $pid"   # bash's own kill: the image has no kill binary
if wait_health unhealthy 120; then
  state="$(docker exec "$(cid)" sh -c "sed -n 's/^State:\t//p' /proc/$pid/status")"
  pass "frozen with SIGSTOP: unhealthy, with TShock.Server still in the process table ($state)"
else
  fail "frozen and still $(health)"
fi
docker exec "$(cid)" bash -c "kill -CONT $pid"
wait_health healthy 120 && pass "thawed: healthy again" || fail "thawed and still $(health)"

echo
echo "=== silent connections take every slot, and the guard ==="
echo
export TERRARIA_GUARD_STATE="$TERRARIA_BACKUP_DIR/guard"
holding() { docker exec "$(cid)" bash -c 'p=$(printf %04X "$1"); awk -v p=":$p" "NR>1 && \$2 ~ p\"\$\" && \$4 == \"08\"" /proc/net/tcp /proc/net/tcp6 | grep -c .' _ "$TERRARIA_SERVER_PORT"; }
out="$(scripts/guard.sh 2>&1)"
grep -q "listening: nothing to do" <<<"$out" && pass "listening: the guard does nothing" || fail "guard on a listening server: $out"
# Forty connections that open and say nothing, the way a scanner does.
silent() { for _ in $(seq 1 "$1"); do (exec 3<>"/dev/tcp/127.0.0.1/$TERRARIA_SERVER_PORT") 2>/dev/null; sleep 0.05; done; sleep 2; }
silent 40
if scripts/listening.sh; then
  fail "forty silent connections at 8 + 20, and the game port still listens: the fault this guards against did not happen"
else
  h="$(holding)"
  [ "$h" = 28 ] && pass "forty silent connections at TShock's own 8 + 20: the game port stopped listening, $h of them held in CLOSE_WAIT" \
    || fail "the port closed at 8 + 20 with $h connections held, not 28"
fi
st="$(scripts/status.sh)"; rc=$?
[ "$rc" = 1 ] && grep -q '"status": "Not accepting players"' <<<"$st" && grep -q '"players": 0' <<<"$st" \
  && pass "status: $st, exit 1, while REST still answers" || fail "status with the port closed: exit $rc, $st"
wait_health unhealthy 120 && pass "the health check went red: it asks the game port, not the process" || fail "port closed and still $(health)"
starts() { docker inspect -f '{{.RestartCount}} {{.State.StartedAt}}' "$(cid)"; }
before="$(starts)"
out="$(scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q "acting after 120s" <<<"$out" && pass "closed just now: the guard waits ($out)" || fail "closed now: exit $rc, $out"
echo $(( $(date +%s) - 150 )) >"$TERRARIA_GUARD_STATE"
out="$(TERRARIA_PLAYERS="" scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q "not acting on a guess" <<<"$out" && pass "closed 150s, players unknown: exit 1, no restart" || fail "unknown players: exit $rc, $out"
out="$(TERRARIA_PLAYERS=2 scripts/guard.sh 2>&1)"; rc=$?
out2="$(TERRARIA_PLAYERS=2 scripts/guard.sh 2>&1)"
[ "$rc" = 0 ] && grep -q "2 player(s) are on and unaffected" <<<"$out" && grep -q "still closed" <<<"$out2" \
  && pass "closed, two players on: warned once, then waits" || fail "players on: exit $rc, $out / $out2"
for i in 1 2 3 4 5 6; do echo $(( $(date +%s) - 3600 * i )); done >"$TERRARIA_GUARD_STATE.restarts"
out="$(scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q "6 restarts in 24 hours; not restarting" <<<"$out" && pass "six restarts in 24 hours: stops, exit 1" || fail "restart cap: exit $rc, $out"
[ "$(starts)" = "$before" ] && pass "and none of those five decisions restarted the server" || fail "the server was restarted by a decision that must not restart it"
echo $(( $(date +%s) - 90000 )) >"$TERRARIA_GUARD_STATE.restarts"
# This restart is said to a webhook: a listener on this machine takes the post
# and writes down the path it was sent to, and a curl in front of the real one
# writes down its arguments. The webhook's address is its key: it must reach
# curl on stdin, never as an argument.
KEY="k$(openssl rand -hex 12)"
mkdir -p "$TERRARIA_BACKUP_DIR/bin"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" >>"%s/curl.argv"\nexec "%s" "$@"\n' "$TERRARIA_BACKUP_DIR" "$(command -v curl)" >"$TERRARIA_BACKUP_DIR/bin/curl"
chmod +x "$TERRARIA_BACKUP_DIR/bin/curl"
python3 -c '
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        open(sys.argv[1], "a").write(self.path + "\n")
        self.send_response(200); self.end_headers()
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(sys.argv[2], "w").write(str(s.server_port))
s.serve_forever()' "$TERRARIA_BACKUP_DIR/hook.paths" "$TERRARIA_BACKUP_DIR/hook.port" &
hookpid=$!
for _ in $(seq 1 40); do [ -s "$TERRARIA_BACKUP_DIR/hook.port" ] && break; sleep 0.25; done
out="$(PATH="$TERRARIA_BACKUP_DIR/bin:$PATH" TERRARIA_GUARD_WEBHOOK="http://127.0.0.1:$(cat "$TERRARIA_BACKUP_DIR/hook.port")/hooks/$KEY" scripts/guard.sh 2>&1)"; rc=$?
kill "$hookpid" 2>/dev/null
[ "$rc" = 0 ] && grep -q "restarted, and it listens again after" <<<"$out" && scripts/listening.sh \
  && pass "closed 2 min, nobody on: ${out#* * }" || fail "the restart: exit $rc, $out"
grep -qx "/hooks/$KEY" "$TERRARIA_BACKUP_DIR/hook.paths" 2>/dev/null && [ -s "$TERRARIA_BACKUP_DIR/curl.argv" ] && ! grep -q "$KEY" "$TERRARIA_BACKUP_DIR/curl.argv" \
  && pass "said to the webhook, whose address was not among curl's arguments" \
  || fail "the webhook: posts to $(tr '\n' ' ' <"$TERRARIA_BACKUP_DIR/hook.paths" 2>/dev/null), the address among curl's arguments $(grep -c "$KEY" "$TERRARIA_BACKUP_DIR/curl.argv" 2>/dev/null) time(s)"
[ "$(grep -c . "$TERRARIA_GUARD_STATE.restarts")" = 1 ] && pass "the restart is counted, and a stamp older than a day dropped" || fail "restart stamps: $(cat "$TERRARIA_GUARD_STATE.restarts")"
wait_health healthy 120 && pass "healthy again" || fail "after the guard's restart: $(health)"
probe "after the guard's restart"
st="$(scripts/status.sh)" && grep -q '"status": "Online"' <<<"$st" && pass "status: Online again" || fail "status after the restart: $st"
[ "$(slots)" = "MaxSlots 10 ReservedSlots 245 " ] && [ "$(max)" = 10 ] && pass "start.sh wrote 10 and 245 back on the restart, and the cap is 10 again" \
  || fail "after the restart: $(slots), cap $(max)"

echo
echo "=== 255 slots, and housekeeping ==="
echo
silent 254
h="$(holding)"
scripts/listening.sh && [ "$h" = 254 ] && pass "254 silent connections at 10 + 245: $h held in CLOSE_WAIT, and the game port still listens" \
  || fail "254 silent connections: $h held, listening exit $(scripts/listening.sh; echo $?)"
before="$(starts)"
hk() { TERRARIA_GUARD_WEBHOOK=http://127.0.0.1:9/unreachable scripts/guard.sh "$@" 2>&1; }
out="$(hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "254 dead connection(s) holding slots; up 0 h, cleared once up 12 h" <<<"$out" && pass "dead connections, up minutes: left until 12 h up" || fail "young: exit $rc, $out"
out="$(TERRARIA_UPTIME="" hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "how long the server has been up cannot be read" <<<"$out" && pass "uptime unknown: nothing" || fail "uptime unknown: exit $rc, $out"
out="$(TERRARIA_DEAD_CONNECTIONS="" hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "cannot be counted" <<<"$out" && pass "dead connections uncountable: nothing" || fail "dead unknown: exit $rc, $out"
export TERRARIA_GUARD_HOUSEKEEP_AFTER=0
out="$(TERRARIA_PLAYERS="" hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "player count cannot be read, so not clearing on a guess" <<<"$out" && pass "old enough, players unknown: nothing" || fail "players unknown: exit $rc, $out"
out="$(TERRARIA_PLAYERS=3 hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "3 player(s) on, so not clearing them now" <<<"$out" && pass "old enough, three players on: nothing" || fail "players on: exit $rc, $out"
/bin/cp -f "$TERRARIA_GUARD_STATE.restarts" "$TERRARIA_GUARD_STATE.restarts.kept"
for i in 1 2 3 4 5 6; do echo $(( $(date +%s) - 3600 * i )); done >"$TERRARIA_GUARD_STATE.restarts"
out="$(hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "6 restarts in 24 hours already, so not clearing them now" <<<"$out" && pass "old enough, empty, six restarts today: the shared cap holds it" || fail "cap: exit $rc, $out"
/bin/mv -f "$TERRARIA_GUARD_STATE.restarts.kept" "$TERRARIA_GUARD_STATE.restarts"
out="$(hk --dry-run)"; rc=$?
[ "$rc" = 0 ] && grep -q "would restart to clear 254 dead connection(s)" <<<"$out" && pass "dry run: ${out#* * }" || fail "dry run: exit $rc, $out"
[ "$(starts)" = "$before" ] && pass "and none of those seven decisions restarted the server" || fail "a housekeeping decision that must not restart did"
silent 1
h="$(holding)"
scripts/listening.sh && fail "the 255th silent connection, and the port still listens ($h held)" \
  || { [ "$h" = 255 ] && pass "the 255th closes it: $h held, every slot Terraria has" || fail "closed with $h held, not 255"; }
echo $(( $(date +%s) - 150 )) >"$TERRARIA_GUARD_STATE"
out="$(TERRARIA_GUARD_HOUSEKEEP_AFTER=43200 scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q "restarted, and it listens again after" <<<"$out" && pass "closed at 255, nobody on: the guard restarted it" || fail "the restart at 255: exit $rc, $out"
silent 5
stamps="$(grep -c . "$TERRARIA_GUARD_STATE.restarts")"
out="$(hk)"; rc=$?
[ "$rc" = 0 ] && grep -q "housekeeping: empty, up 0 h, 5 dead connection(s) on the game port; restarted to clear them, listening again after" <<<"$out" \
  && scripts/listening.sh && [ "$(holding)" = 0 ] \
  && pass "empty, five dead connections, old enough: ${out#* * }; none held now, and nothing sent to a webhook that would have failed it" \
  || fail "housekeeping restart: exit $rc, $out, held $(holding)"
[ "$(grep -c . "$TERRARIA_GUARD_STATE.restarts")" = $(( stamps + 1 )) ] && pass "it counts against the same daily cap" || fail "restart stamps after housekeeping: $(cat "$TERRARIA_GUARD_STATE.restarts")"
unset TERRARIA_GUARD_HOUSEKEEP_AFTER
wait_health healthy 120 && pass "healthy again" || fail "after housekeeping: $(health)"
pid="$(docker exec "$(cid)" bash -c 'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" = TShock.Server ] && echo "${p#/proc/}"; done' | head -1)"

echo
echo "=== moderation, on a server in Asia/Tokyo ==="
echo
out="$(scripts/admin.sh ban 'Ghost One' 60 'e2e')"; rc=$?
[ "$rc" = 0 ] && pass "ban: $out" || fail "ban: exit $rc, $out"
listed="$(scripts/admin.sh bans | grep 'name:Ghost One')"
want="$(date -u -d '+60 min' '+%H:%M' 2>/dev/null || date -u -v+60M '+%H:%M')"
grep -q "until .* $want UTC" <<<"$listed" && pass "the list says it ends at $want UTC, 60 minutes from now" || fail "the list says: $listed (want $want UTC)"
# The same 60 minutes with a trailing Z, sent the way the API invites.
end_z="$(date -u -d '+60 min' +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -v+60M +%Y-%m-%dT%H:%M:%S)Z"
scripts/rest.sh v3/bans/create identifier='name:With Z' end="$end_z" >/dev/null 2>&1
listed_z="$(scripts/admin.sh bans | grep 'name:With Z')"
grep -q "until .* $want UTC" <<<"$listed_z" && fail "with a Z suffix the ban still ends at $want: the zone handling this works around is gone" \
  || pass "with a Z suffix the same ban is listed $listed_z, not $want: why admin.sh sends none"
scripts/admin.sh unban 'With Z' >/dev/null
out="$(scripts/admin.sh unban 'Ghost One')" && ! grep -q 'name:Ghost One' <<<"$(scripts/admin.sh bans)" && pass "unban: $out, and gone from the list" || fail "unban: $out"
scripts/admin.sh unban 'Ghost One' >/dev/null 2>&1 && fail "a second unban of the same name said it worked" || pass "a second unban says not banned, exit 1"
out="$(scripts/admin.sh ban 'Banned Before Backup' 0)" && pass "permanent ban: $out" || fail "permanent ban: $out"
out="$(scripts/admin.sh kick Nobody 2>&1)" && fail "kick of nobody said it worked: $out" || pass "kick of nobody: $out"
scripts/admin.sh say "e2e & co" >/dev/null && pass "say: answered 200" || fail "say failed"
before="$(docker exec "$(cid)" stat -c %y "/worlds/$TERRARIA_WORLD_FILE.wld")"
out="$(scripts/admin.sh save 2>&1)" && [ "$(docker exec "$(cid)" stat -c %y "/worlds/$TERRARIA_WORLD_FILE.wld")" != "$before" ] \
  && pass "save waits for the file: $out" || fail "save: $out"

echo
echo "=== backup ==="
echo
# Watched by the probe: every command line in the container and on the host
# is sampled while the backup asks TShock to save and archives.
rc=0
# shellcheck disable=SC2016  # $1 is the inner bash's own argument
pout="$(tests/secret-probe.sh during "the backup" bash -c 'scripts/backup.sh >"$1" 2>&1' _ "$TERRARIA_BACKUP_DIR/backup.out" 2>&1)" || rc=$?
out="$(cat "$TERRARIA_BACKUP_DIR/backup.out")"
[ "$rc" = 0 ] && pass "${pout##*$'\n'}" || fail "the backup under the probe: $(tr '\n' ' ' <<<"$pout")"
archive="$(find "$TERRARIA_BACKUP_DIR" -name 'terraria-*.tar.gz' | head -1)"
if [ "$rc" = 0 ] && [ -n "$archive" ]; then pass "backup: ${out#* * }"; else fail "backup: exit $rc, $out"; echo; echo "passed: $PASSED   failed: $FAILED"; exit 1; fi
amode="$(stat -c %a "$archive" 2>/dev/null || stat -f %Lp "$archive")"
[ "$amode" = 600 ] && pass "the archive is mode 600, owned by $(stat -c %U "$archive" 2>/dev/null || stat -f %Su "$archive")" || fail "the archive is mode $amode"
list="$(tar -tzf "$archive")"
grep -qx "worlds/$TERRARIA_WORLD_FILE.wld" <<<"$list" && grep -qx tshock/tshock.sqlite <<<"$list" && ! grep -q '^tshock/logs/.' <<<"$list" \
  && pass "it holds the world and tshock.sqlite, and no logs" || fail "the archive holds: $(tr '\n' ' ' <<<"$list")"

echo
echo "=== a crash Docker restarts, said once by the guard ==="
echo
# A death TShock cannot catch, as its own user. start.sh exits with
# its status, Docker starts the container again, and the health check goes
# green with the fresh one; the guard must say it once.
out="$(scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q "restarted .* since" <<<"$out" && pass "before: the count written down, nothing said about restarts" || fail "before the crash: exit $rc, $out"
pid="$(docker exec "$(cid)" bash -c 'for p in /proc/[0-9]*; do [ "$(cat "$p/comm" 2>/dev/null)" = TShock.Server ] && echo "${p#/proc/}"; done' | head -1)"
# SIGKILL, a death nothing can catch, stands in for a crash. Sent by the
# container's own shell: the image has no kill program, and a `docker exec
# ... kill` fails without a word (the reason this case first passed nothing).
docker exec -u 1000 "$(cid)" sh -c "kill -KILL $pid" || fail "could not send SIGKILL to TShock (pid ${pid:-?})"
for _ in $(seq 1 60); do [ "$(docker inspect -f '{{.RestartCount}}' "$(cid)")" -ge 1 ] && break; sleep 1; done
wait_health healthy 180 || fail "the crashed server did not come back healthy: $(health)"
out="$(scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q "the server restarted 1 time since .*, last exit code 137 (SIGKILL).*TShock exited 137" <<<"$out" \
  && pass "after the crash: $(grep -o 'the server restarted.*(1 in 24 h)' <<<"$out")" || fail "after the crash: exit $rc, $out"
out="$(scripts/guard.sh 2>&1)"; rc=$?
[ "$rc" = 0 ] && ! grep -q "the server restarted" <<<"$out" && pass "the run after: nothing said about it" || fail "the run after the crash: exit $rc, $out"
probe "after the crash"
# The selftest needs a container whose process 1 (or a process sharing its
# output) another process can write to. TShock's cannot be: it runs as uid
# 1000 with no capabilities, and neither process 1 nor TShock lets anyone
# open its standard output, its own uid included (measured). So the canary
# goes to a scratch container on this runner, which proves what the
# selftest is for: that the probe's three collectors see what they look for.
printf 'services:\n  canary:\n    image: alpine:3.22\n    command: ["sleep", "300"]\n' >"$TERRARIA_BACKUP_DIR/canary.yml"
docker compose -p "tr-e2e-$RUN-canary" -f "$TERRARIA_BACKUP_DIR/canary.yml" up -d >/dev/null 2>&1
if out="$(PROBE_PROJECT="tr-e2e-$RUN-canary" PROBE_COMPOSE="$TERRARIA_BACKUP_DIR/canary.yml" tests/secret-probe.sh selftest 2>&1)"; then pass "${out//$'\n'/; }"; else fail "secret probe selftest: $out"; fi
docker compose -p "tr-e2e-$RUN-canary" -f "$TERRARIA_BACKUP_DIR/canary.yml" down -t 0 >/dev/null 2>&1

echo
echo "=== the way out ==="
echo
before="$(docker exec "$(cid)" stat -c %Y "/worlds/$TERRARIA_WORLD_FILE.wld")"
sleep 2
# tests/clean-stop.sh: seconds, the exit code, Docker's SIGKILL or not, and
# TShock's own "Saving before exit".
out="$(CLEAN_STOP_PROJECT="$COMPOSE_PROJECT_NAME" CLEAN_STOP_COMPOSE="$F" tests/clean-stop.sh terraria-server "Saving before exit" 2>&1)"; rc=$?
[ "$rc" = 0 ] && pass "${out%%$'\n'*}" || fail "the stop: $out"
code="$(docker inspect -f '{{.State.ExitCode}}' "$(cid)")"
after="$(docker run --rm -v "$TERRARIA_VOLUME_PREFIX-worlds:/w" --entrypoint stat "$IMAGE" -c %Y "/w/$TERRARIA_WORLD_FILE.wld")"
grep -q 'Saving before exit' <<<"$(docker logs "$(cid)" 2>&1)" && [ "$code" = 0 ] && [ "$after" -gt "$before" ] \
  && pass "stop: TShock saved the world on the way out and exited 0" || fail "stop: exit $code, world $before -> $after"
# Without the wrapper: the image's own entrypoint on a copy of the world.
for v in tshock worlds plugins; do
  docker volume create "tr-e2e-$RUN-stock-$v" >/dev/null
  docker run --rm --user 0:0 --entrypoint bash -v "$TERRARIA_VOLUME_PREFIX-$v:/from:ro" -v "tr-e2e-$RUN-stock-$v:/to" "$IMAGE" -c 'cp -a /from/. /to/' >/dev/null
done
docker run -d --name "tr-e2e-$RUN-stock" -i -e DOTNET_BUNDLE_EXTRACT_BASE_DIR=/tmp/b -e HOME=/tmp \
  -v "tr-e2e-$RUN-stock-tshock:/tshock" -v "tr-e2e-$RUN-stock-worlds:/worlds" -v "tr-e2e-$RUN-stock-plugins:/plugins" \
  "$IMAGE" -world "/worlds/$TERRARIA_WORLD_FILE.wld" -port 7777 >/dev/null
for _ in $(seq 1 120); do grep -q 'Server started' <<<"$(docker logs "tr-e2e-$RUN-stock" 2>&1)" && break; sleep 1; done
before="$(docker exec "tr-e2e-$RUN-stock" stat -c %Y "/worlds/$TERRARIA_WORLD_FILE.wld")"
sleep 2
docker stop -t 60 "tr-e2e-$RUN-stock" >/dev/null
code="$(docker inspect -f '{{.State.ExitCode}}' "tr-e2e-$RUN-stock")"
after="$(docker run --rm -v "tr-e2e-$RUN-stock-worlds:/w" --entrypoint stat "$IMAGE" -c %Y "/w/$TERRARIA_WORLD_FILE.wld")"
[ "$code" = 143 ] && [ "$after" = "$before" ] && pass "the image's own entrypoint: exit 143, the world file untouched, so start.sh is what saves it" \
  || fail "the image's own entrypoint: exit $code, world $before -> $after (the comment in the compose file would be wrong)"

echo
echo "=== restore, into fresh volumes ==="
echo
R="tr-e2e-$RUN-restored"
for v in tshock worlds plugins; do docker volume create "$R-$v" >/dev/null; done
# Refusals first: each leaves the fresh volumes empty.
bad="$TERRARIA_BACKUP_DIR/no-db.tar.gz"
mkdir -p "$TERRARIA_BACKUP_DIR/x" && tar -xzf "$archive" -C "$TERRARIA_BACKUP_DIR/x" && rm -f "$TERRARIA_BACKUP_DIR/x/tshock/tshock.sqlite" \
  && tar -czf "$bad" -C "$TERRARIA_BACKUP_DIR/x" worlds tshock plugins
out="$(TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R scripts/restore.sh "$bad" 2>&1)" && fail "an archive without tshock.sqlite was restored" \
  || pass "refused without tshock.sqlite: ${out%%;*}"
out="$(TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R TERRARIA_WORLD_FILE=other-world scripts/restore.sh "$archive" 2>&1)" && fail "an archive of another world's name was restored" \
  || pass "refused for a compose file that starts another world: ${out:0:120}..."
empty="$(docker run --rm -v "$R-worlds:/w" --entrypoint sh "$IMAGE" -c 'ls -A /w | grep -c .')"
[ "$empty" = 0 ] && pass "and the refusals changed nothing" || fail "after the refusals the fresh worlds volume holds $empty entr(ies)"
out="$(TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R scripts/restore.sh "$archive" 2>&1)"; rc=$?
[ "$rc" = 0 ] && pass "restore: $(head -1 <<<"$out")" || fail "restore: exit $rc, $out"
TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R TERRARIA_SERVER_PORT=17778 docker compose -f "$F" up -d >/dev/null 2>&1
for _ in $(seq 1 180); do
  [ "$(docker inspect -f '{{.State.Health.Status}}' "$(COMPOSE_PROJECT_NAME=$R docker compose -f "$F" ps -q terraria-server)" 2>/dev/null)" = healthy ] && break
  sleep 1
done
st="$(TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R TERRARIA_SERVER_PORT=17778 scripts/status.sh)"
grep -q '"status": "Online"' <<<"$st" && grep -q '"world": "CI World"' <<<"$st" && pass "the restored server is up, in the same world: $st" || fail "the restored server: $st"
grep -q 'name:Banned Before Backup permanent' <<<"$(TERRARIA_VOLUME_PREFIX=$R COMPOSE_PROJECT_NAME=$R scripts/admin.sh bans)" \
  && pass "and the ban made before the backup is still there" || fail "the ban made before the backup is gone"
generated="$(docker logs "$(COMPOSE_PROJECT_NAME=$R docker compose -f "$F" ps -q terraria-server)" 2>&1 | grep -cE 'Generating world|Creating world')"
[ "$generated" = 0 ] && pass "no world was generated on the way" || fail "the restored server generated a world"

echo
echo "passed: $PASSED   failed: $FAILED"
[ "$FAILED" -eq 0 ]
