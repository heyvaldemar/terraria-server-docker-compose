# Terraria server using Docker Compose

[![Deployment Verification](https://github.com/heyvaldemar/terraria-server-docker-compose/actions/workflows/deployment-verification.yml/badge.svg?branch=main)](https://github.com/heyvaldemar/terraria-server-docker-compose/actions/workflows/deployment-verification.yml)
[![OpenSSF Best Practices](https://www.bestpractices.dev/projects/15914/badge)](https://www.bestpractices.dev/projects/15914)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

A Terraria server on TShock, the community's server, from TShock's own image, pinned by digest and run as uid 1000 with no capabilities. Its admin API is published nowhere, a stop saves the world, and every claim below is checked against the real server on every change.

Terraria is small enough to run whole in CI: no game download, a small world in under a minute. So this template's tests start the server itself, from empty volumes, and the ones that say "without this, that" run both ways.

```bash
git clone https://github.com/heyvaldemar/terraria-server-docker-compose
cd terraria-server-docker-compose
cp .env.example .env && $EDITOR .env      # a world name, a size, a password if you want one
for v in tshock worlds plugins; do docker volume create terraria-server-$v; done
docker compose -f terraria-server-docker-compose.yml -p terraria up -d
```

The first start builds one layer on the pinned image, generates the world and starts. Watch it:

```bash
docker compose -p terraria logs -f terraria-server
docker compose -p terraria ps          # healthy once the world is loaded and the game listens
```

Players join from Terraria's multiplayer menu with the host's address and port 7777, TCP.

**Known issue: clients on Terraria 1.4.6 cannot join yet.** The pinned TShock, 6.2.1, serves Terraria 1.4.5.8, and a client of a newer version is refused until TShock publishes a release for it. Nothing on the host is broken, and the vanilla server is not a way around it: this template runs TShock. Watch [TShock's releases](https://github.com/Pryaxis/TShock/releases); when one serves the new version, `./update.sh` moves to it. `scripts/version-check.sh` says whether the server is behind the newest dedicated server Re-Logic has published. It counts only list entries that are exactly `terraria-server-<digits>.zip`. If the list returns anything else, the state is `list-unusable` (exit 4): nothing is compared, and the newest TShock release and the Terraria version its title names are printed as information. An empty or unreadable list is `unknown` (exit 3).

**Become the server's owner once.** TShock prints a one-time setup code on the first start. Join the game and type `/setup <code>`; it makes you a superadmin, and the code stops working.

```bash
docker compose -p terraria exec terraria-server cat /tshock/setup-code.txt
```

## What this file knows that a fresh one does not

**A stop saves the world.** TShock does not save on SIGTERM. Run the way the image runs it, `docker compose stop` ended the server in under a second, exit 143, and the world on disk was whatever the last autosave wrote. `scripts/start.sh` is the entrypoint here: TShock reads its console from a pipe the script holds open, and the stop signal becomes `off`, TShock's own command that saves the world and shuts down. The test stops the server both ways and compares the world file: rewritten and exit 0 through the script, untouched and exit 143 without it.

**It runs as uid 1000, with nothing.** The official image runs as root, and TShock writes into its own program directory, so as any other user it cannot start. One layer (`Dockerfile`) gives that directory and the three volume paths to uid 1000; the compose file drops every capability and sets `no-new-privileges`. As uid 1000 the server also stopped once more before it started, on "Failed to determine location for extracting embedded files": `TShock.Server` is a .NET single-file bundle that unpacks itself into a directory only root can write, so `DOTNET_BUNDLE_EXTRACT_BASE_DIR` points it at `/tmp`. The test reads the running process's uid and its effective capabilities, `0000000000000000`.

**The admin API is published nowhere, and its token is in nothing you can read.** TShock's REST API can ban, kick, run any console command and read the account database. It answers on 7878 inside the container only. `scripts/start.sh` turns it on and makes its token on the first start, 48 hex characters from `/dev/urandom`, kept in `config.json` at mode 600; `scripts/rest.sh` reads and uses it inside the container, over bash's `/dev/tcp`, because the image has no curl, wget or python. The token is in no `.env`, no environment variable, no command line and no log; the test pipes `docker inspect` and the container log into the container and looks for it there.

**Healthy means the game listens and answers.** REST `/status` answers 200 while the world is still being generated: measured here, for 98 seconds of a large world's first start, before the game had opened its port. A check on the process name stays green for a frozen server. So the check asks two things: is the game port in LISTEN in the container's `/proc/net/tcp`, read rather than connected to, because every probe of the game port is logged as a player arriving and leaving; and does REST answer. A probe that speaks the game is worse still: measured on 2026-11-08 against TShock 6.2.1, a ConnectRequest is answered in 50 ms, and every one of them writes "is connecting" and "was booted" to the log and makes the server save and back up the world. So the check never speaks the game protocol. It asks from inside the container: healthy does not prove the port is published on the host or open in your firewall. The test freezes the server with SIGSTOP and watches it go unhealthy with its process still there, then thaw and come back.

**The memory ceiling is measured.** At the first start, generating the world, an empty server peaked at 386 MiB for a small world, 454 MiB for a medium one and 663 MiB for a large one (cgroup `memory.peak`). The limit is 2 GB, with no swap on top, so a leak here cannot get some other container killed and a tick that pages is not a stutter every player sees. Players and a long-played world add to it; raise `TERRARIA_SERVER_MEMORY_LIMIT` with them.

**A ban is judged by the ban list, never by the status code.** Measured against TShock 6.2.1: `/v3/bans/create` writes the ban and then answers 500, "Object reference not set to an instance of an object", because its next step, kicking matching players who are online, trips over the empty slots. `scripts/admin.sh ban` looks the ban up afterwards and checks its end against the one asked for, and kicks a player who is on by itself.

**A timed ban's end is UTC without a zone suffix.** TShock takes a ban's start as UTC and parses its end with .NET's `DateTime.TryParse`, which turns a trailing `Z` into the server's local time. On a server not on UTC, a timed ban then ends hours off. The test runs the server on Asia/Tokyo: a 60-minute ban from `admin.sh` ends 60 minutes later, and the same 60 minutes sent with a `Z` is listed ten hours out. On the machine this template comes from, a 60-minute ban came out already over.

**The three volume paths are all named.** The image declares `/tshock`, `/worlds` and `/plugins` as volumes. Leave one out and Docker makes an anonymous volume for it on every recreate, holding what was written there last time and attached to nothing. All three are external here, so `docker compose down -v` cannot delete the world or the ban list, and the test checks that nothing anonymous is attached.

**The player cap and the reserve live in `.env`, and go into the file TShock reads them from.** TShock 6.2.1 sizes the server's network slots from `config.json` when it reads the file, `MaxSlots` plus `ReservedSlots`, and `/reload` reads it again; a `-maxplayers` flag changes `MaxSlots` in memory and nothing else. On the server this template comes from, started with `-maxplayers 16` over TShock's own 8 and 20, the game had 28 network slots, and a `/reload` would have put the cap back to 8. Here `scripts/start.sh` writes both on every start: `MaxSlots` from `TERRARIA_MAX_PLAYERS` (8), the cap a player meets, and `ReservedSlots` from `TERRARIA_RESERVED_SLOTS`, by default every slot left, 255 minus the cap. A reserved slot takes a player only with TShock's `tshock.reservedslot` permission; its job here is headroom against the next fault. A value outside what Terraria has stops the start with its name, since TShock would cut it without a word. The test reads both numbers in `config.json`, sees the cap survive a `/reload`, then puts TShock's own 8 and 20 in the file and sees a `/reload` take the cap to 8.

**The password lives in `.env`, and goes into a file.** `TERRARIA_SERVER_PASSWORD` is written into `ServerPassword` in `config.json` on every start, escaped, so a quote or a backslash in it works and an empty one opens the server again. It is not passed on TShock's command line, where any user on the host could read it with `ps`.

<a id="when-the-game-port-stops-listening"></a>**Silent connections close the game port, and a guard reopens it.** Terraria gives every accepted TCP connection a client slot and stops listening when none is free, and a connection that never speaks the game's protocol is never released. TShock's maintainers wrote in 2016 that any open socket is treated as a player and moved the issue to the API layer ([Pryaxis/TShock#1023](https://github.com/Pryaxis/TShock/issues/1023)), where it still is. Internet scanners do exactly that. On the server this template comes from, nobody could join, from the LAN or from outside, while the process ran, REST answered and the status page said Online: every connection on the game port was a scanner's, in CLOSE_WAIT or idle. With TShock's own 8 slots and 20 reserved, 28 such connections close the port. This template gives the reserve every slot Terraria has left, so it takes 255: the test shows 254 leaving the port open and the 255th closing it. That moves the day the port closes; it does not stop it coming. Killing the sockets in the kernel does not help, because the game's own bookkeeping holds the slots; a restart does, in about five seconds.

The health check here goes red when the port closes, because it reads the port's LISTEN state, and `scripts/status.sh` says "Not accepting players" instead of Online. Docker does not restart an unhealthy container, so `scripts/guard.sh` does, from a timer every minute, under rules:
- the port closed for two minutes before it acts, since a restart closes it for a few seconds on its own;
- a player count it cannot read means it does nothing and exits 1;
- with players on, it says so once and waits: they are unaffected, and ending their game to let a stranger in would be backwards;
- after six restarts in 24 hours it stops and says so on every run, so a different fault cannot hide in a restart loop;
- otherwise it saves the world, restarts, and proves the port listens again.

And before it gets that far, housekeeping: a server that still listens, has been up 12 hours, has nobody on and holds at least one dead connection (CLOSE_WAIT, the other side long gone) is saved and restarted then, while nobody is there to notice, instead of on the day the port closes, which may be a day with players on and nobody new able to join. It goes to the log, not the webhook, since it is housekeeping and not an incident. It does nothing when the player count, the dead connections or the uptime cannot be read, or with anyone on, and it counts against the same six restarts a day; waiting 12 hours up each time, it can take at most two of them.

On the server this template comes from, scanners filled the slots again about twenty hours after the guard went in. It waited its two minutes, found nobody playing, saved, restarted, and the port listened again five seconds later. It is not a one-off fault: it is what a game port on the internet gets, and without the guard the server would have been silently unjoinable again.

Set `TERRARIA_GUARD_WEBHOOK` to a Mattermost or Slack incoming webhook to hear about every action.

```bash
sudo cp systemd/terraria-guard.service systemd/terraria-guard.timer /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now terraria-guard.timer
scripts/guard.sh --dry-run    # what it would do right now
```

**A crash is said by the guard.** When TShock exits, `start.sh` exits with its status and Docker starts the container again, with the health check green afterwards and nothing else saying the server went down. The guard writes down Docker's restart count on every run and says a restart once, through the webhook too, with the exit code and the reason from Docker's die and oom events (a kill for memory whose oom event Docker stores late is waited for, up to ten seconds); three in a day exit 1. Measured: TShock killed with SIGKILL, Docker brought the container back, and the guard's next run said "the server restarted 1 time since …, last exit code 137 (SIGKILL); its log before that: start.sh: TShock exited 137".

**The webhook's address stays on no command line.** curl reads it from stdin (`--config -`): an argument is visible to every process on the host for as long as curl runs, and the address of an incoming webhook is its key.

**Every script here is read whole before it runs.** bash reads a script as it executes it, and after each command reads on from the same byte offset in whatever the file holds by then. On the server this template comes from, the timer started the guard while its file was being edited in place: a syntax error, a failed unit, and the host's dead man's switch reporting the whole host down. Each script's body is one brace group, which bash parses in full before the first line runs, ending in `exit`. `tests/read-whole.sh` checks the shape of every script and rewrites the guard's file under a running copy, both ways: wrapped, the run finishes as it started; unwrapped, it runs the new text. A `git pull` or `./update.sh` writes new files rather than rewriting these, which a running copy never sees; an editor that saves in place does not.

**The timers run on UTC, with a net under each.** The night the clocks went back an hour, the server this template comes from ran none of its local-time timers for that hour: systemd reads a local calendar such as `*:0/5` in wall-clock time and took the repeated hour as already gone. A calendar in UTC has no repeated hour. Each timer also has `OnUnitActiveSec` a little longer than its period, which a run on time resets before it fires, so a run that is missed for any other reason is made up within one more period. `tests/timers.sh` asks `systemd-analyze` for each calendar's runs from one second before a fall-back (Berlin's, on 25 October 2026), and checks the same calendar without `UTC` skipping the hour, so the test is seen to tell them apart.

## Administration

```bash
scripts/status.sh                          # {"status": "Online", "players": 0, "max": 8, "world": "Terraria"}
scripts/version-check.sh                   # {"state": "behind", ...} exit 1 when the game outran the server; 0 current, 3 unknown, 4 list-unusable
scripts/listening.sh                       # exit 0 when the game port listens; read, never connected to
scripts/admin.sh who
scripts/admin.sh kick <name> [reason]
scripts/admin.sh ban <name> [minutes] [reason]    # no minutes, or 0: permanent
scripts/admin.sh unban <name>
scripts/admin.sh bans
scripts/admin.sh say <message>
scripts/admin.sh save                      # returns once the world file is written
scripts/rest.sh <endpoint> [name=value ...]       # anything else TShock's REST API offers
```

Bans are by character name, so they hold for somebody who has already left. `status.sh` says Online only when the game port listens and REST answers; a server that answers and does not listen is `"Not accepting players"`, exit 1. An unknown player count is not zero: when TShock does not answer, it says `"Unknown"` with `null` players and exits 1, never "Online" with nobody on.

## Backups

```bash
scripts/backup.sh                                   # into ./backups, the newest 14 kept
scripts/restore.sh backups/terraria-20261025-043000.tar.gz
```

The archive holds the world and TShock's directory: `config.json`, and `tshock.sqlite`, the accounts, groups and bans. A restore of the world without that database lets every banned player back in, so `restore.sh` refuses an archive without it. The world is saved through REST first, and the save is waited for: TShock answers 200 when it has queued the save on the game's thread and writes the file a moment later, so `admin.sh save` returns only once the world file has changed and then stopped changing. The archive is the world as it is, not as the last autosave left it, and not half written. A backup is judged by what it holds: it is written as `.partial` and kept only once it is shown to contain both the world and the database. Archives are mode 600, because `config.json` holds the REST token.

**The world has to be the one the compose file names.** The server starts `/worlds/<TERRARIA_WORLD_FILE>.wld` with `-autocreate`, so a world under any other name is not an error to it: it generates a new world and starts, healthy, in it. `restore.sh` refuses an archive whose world is not the one `.env` names, and says which name to set. It moves what each volume holds into `.before-restore-<time>` inside that volume first, extracts, and compares every file at its live path with the archive by sha256. The server has to be stopped; it would write the world in its memory over the restored one on the way out.

The test restores into fresh volumes on a second project and port, starts it, and asks it: the same world, no world generated, and a ban made before the backup still listed.

## Updating

**The template:** the pin lives in the `x-images` block at the top of the compose file, as an interpolation default, and the `Dockerfile` builds from it on every `up` (from the layer cache when nothing moved), so a `git pull` delivers the image this repository has tested with no separate build to forget. The tag is TShock's release; the Terraria version it serves is in TShock's release notes. `./update.sh` moves to the latest release tag, refuses to cross a major unattended, and names any new required variable before anything has moved. A new TShock release changes the server under the people on it, so update when nobody is.

## Testing

`tests/e2e-game.sh` starts the real server from empty volumes through this compose file, on a CI runner, on every change and every day. It checks the process (uid 1000, no capabilities, no anonymous volume); the API (nothing on the host's 7878, published nowhere, `config.json` mode 600, a 48-character token found in neither `docker inspect` nor the log); the password from `.env` with a quote and a backslash in it; `status.sh`; the health check, never healthy while the world is generated, unhealthy when the server is frozen and healthy when it thaws; the cap and the reserve in `config.json`, a `/reload` keeping the cap, a `/reload` over TShock's own 8 and 20 taking it to 8, and a restart writing both back; at 8 + 20, 28 silent connections closing the game port, with the status saying "Not accepting players" and the health check red while REST answers, and the guard waiting, refusing to guess, leaving players be, stopping at its daily cap and otherwise restarting and proving the port is back; at 10 + 245, 254 silent connections leaving the port open and the 255th closing it; housekeeping leaving an empty server with dead connections alone while it is young, when a reading is unknown, with players on and at the daily cap, and otherwise restarting it with the dead connections gone and nothing sent to the webhook; a 60-minute ban on Asia/Tokyo time ending in 60 minutes, and the same ban sent with a `Z` that does not; unban, a second unban refused, a kick of nobody refused, say, save; the backup's contents and mode; a stop that saves the world and exits 0 (`tests/clean-stop.sh`: a second of the 60-second grace period, TShock's "Saving before exit"), and the image's own entrypoint that exits 143 with the world file untouched; the join password, given a value of its own, in neither `docker compose logs`, TShock's own logs, a command line in the container nor the host's `ps`, after the first start, across the backup, after the guard's restart and after a crash (`tests/secret-probe.sh`); a crash Docker restarts, said once by the guard; a webhook post whose address is not among curl's arguments; and a restore into fresh volumes, after two refusals that leave them empty, that comes back in the same world with its bans.

CI also lints the shell and the workflows, scans the pinned image with Trivy, and checks daily that the pin still resolves to what upstream publishes and is TShock's newest release.

## Supply chain trust

| Image | Source | Pinned |
|---|---|---|
| `ghcr.io/pryaxis/tshock` | [github.com/Pryaxis/TShock](https://github.com/Pryaxis/TShock), GPL-3.0, built by the project's own CI | tag and digest, in the compose file |
| `terraria-server-docker-compose:local` | `Dockerfile` here: the pin above, owned by uid 1000 | built from the pin on every `up` |

The scripts' helper containers are the local image too, so nothing else is pulled to touch the volumes. TShock is GPL-3.0 and is not copied into this repository; the template is MIT.

### Verify what you deploy

Every release carries three files made on GitHub's runner with a short-lived identity and no stored key: `terraria-server-docker-compose-<tag>.tar.gz`, a `git archive` of exactly the tree the tag points at; `terraria-server-docker-compose-<tag>.tar.gz.sigstore.json`, a keyless [Sigstore](https://www.sigstore.dev/) signature over it; and `terraria-server-docker-compose-<tag>.intoto.jsonl`, [SLSA](https://slsa.dev/) build provenance from the SLSA generator. To check them with nothing from this repository trusted:

```bash
cosign verify-blob terraria-server-docker-compose-<tag>.tar.gz \
  --bundle terraria-server-docker-compose-<tag>.tar.gz.sigstore.json \
  --certificate-identity https://github.com/heyvaldemar/terraria-server-docker-compose/.github/workflows/release-assets.yml@refs/tags/<tag> \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com

slsa-verifier verify-artifact terraria-server-docker-compose-<tag>.tar.gz \
  --provenance-path terraria-server-docker-compose-<tag>.intoto.jsonl \
  --source-uri github.com/heyvaldemar/terraria-server-docker-compose \
  --source-tag <tag>
```

The identity is exact: this repository's `release-assets.yml`, on the tag you deploy. A signature from any other workflow, or from this one on another ref, fails the check. Each release was signed by the run that published it, so its provenance names the tag. The workflow that makes them is [`release-assets.yml`](.github/workflows/release-assets.yml).

---

## About the maintainer

<div align="center">

**Maintained by [Vladimir Mikhalev](https://github.com/heyvaldemar)** · Docker Captain · CNCF Ambassador · IBM Champion · AWS Community Builder

[YouTube](https://www.youtube.com/channel/UCf85kQ0u1sYTTTyKVpxrlyQ?sub_confirmation=1) · [Blog](https://heyvaldemar.com) · [LinkedIn](https://www.linkedin.com/in/heyvaldemar/)

</div>
