#!/usr/bin/env bash
# Installs or upgrades a Nebulium home on a Linux server, as a system service under its own user.
#
#   sudo bash install.sh [--domain home.example.com | --tailscale | --lan | --public-url https://… | --local-only] [--port N]
#   sudo bash install.sh --claim nbi_… --handoff KEY [--relay-only]   (the command the Nebulium app gives: no domain,
#        no pairing code; --relay-only: never ports 80 and 443, the relay only)
#   sudo bash install.sh --uninstall [--purge]
#   Once installed, Tailscale as one more way in beside the relay, on and off at any time with no new install:
#   sudo /opt/<name>/cli tailscale on | off | status   (nebulium/reach/tailscale-cli.ts; guide: docs/tailscale.md)
#   --no-browser: leave out what the Agents' browser needs from the system (below)
#   --no-desktop: leave out what an Agent's own desktop needs (below)
#
# With no bundle it downloads the current release (nebulium.ai, GitHub as the fallback). It also runs from an unpacked
# bundle (it sits beside app/ and node/), or with one given:
#   sudo bash install.sh --bundle /path/or/https-url/nebulium-runtime-…-linux-x64.tar.gz [--sha256 HEX]
#
# What it does, and nothing else: installs bubblewrap and socat (the sandbox bots run in), makes a system user, puts
# the bundle in /opt/<name>, keeps data in /var/lib/<name>, writes one systemd unit, starts it, and prints a pairing
# code. It never touches another service, a firewall, or ports it was not given, and it refuses a name whose user,
# folders or unit already exist and are not its own. For the Agents' browser (unless --no-browser) it also installs
# Chrome's system libraries and fonts and Xvfb (its virtual screen) with apt and puts a root-owned Chrome for Testing in /opt/<name>/browser (pinned
# by SHA-256; from dl.nebulium.ai, else npmmirror, else Google), with the AppArmor rule that lets that one Chrome use its
# sandbox on Ubuntu 23.10 and later; the home fetches its browser engine itself. For an Agent's own desktop (unless
# --no-desktop) it puts a pinned podman of the home's own in /opt/<name>/podman and gives the home's user subordinate
# ids and a user manager with cgroup delegation; the home downloads the desktop image itself. None of that stops an
# installation.
# With the sandbox on (the default) it also writes <name>-host-admin.service: a root helper that runs, one at a time,
# the commands the owner approved on her own device for an Agent to run as administrator (nebulium/hands/host/helper.ts;
# every request and its exit code in /var/log/<name>-host-admin.log). It runs nothing while the Agents' sandbox is off.
# It also writes <name>-tailscale.path and .service: the root helper behind the phone's Tailscale switch
# (nebulium/reach/tailscale-helper.ts). The home writes one of three words (install, on, off) to a request file; the
# helper installs Tailscale with Tailscale's own installer, turns the way on or off, and answers in /etc/<name>.
# And <name>-auto-upgrade.timer and .service: once a night, at a moment of its own between 03:00 and 05:00 server time,
# it touches a file in the home's data as the home's user, and nothing else; the home then upgrades itself as the
# phone's 升级 does, when that is on (the default) and every Agent is idle (nebulium/phone/auto-upgrade.ts).
# Running it again upgrades in place: the data and the options given before are kept, and a version that does not
# start is replaced by the one that ran.
#
# --claim (the account mode): made to be pasted whole into a VPS provider's "startup script" / "user data" field and
# run unattended as root at first boot, with no terminal. It waits for the network, installs, and leaves the code and
# the key with the home (reach-claim.json, 0600); the home links itself to the person's account, gets the address
# <label>.home.nebulium.ai with its certificate (ports 80 and 443; taken or not reachable: through the relay instead,
# and the home runs all the same) and hands the app its pairing. Everything said goes to /var/log/nebulium-install.log
# too, and a step that fails is told to the account service by a fixed code, so the app can say what went wrong.
set -euo pipefail
# What it makes is read by the home's own user (the program in /opt/<name>, unpacked with --no-same-permissions), so
# the caller's umask is not taken: under 077 or 027 (a hardened image, a shell set so) the unit could not even enter
# its working directory, and the installation stopped with start_failed. Files meant to be private say so themselves.
umask 022

NAME=nebulium
PORT=""
REACH=""
REACH_ARG=""
REACH_SET=0
BUNDLE="${NEB_BUNDLE_URL:-}"
SHA256=""
SANDBOX=""
UNINSTALL=0
HOST_PREP=0
# (#277 round 11, Codex 3) Run by the upgrade's own unit as it ends (phone/runtime-care.ts installerCommand: ExecStopPost):
# this run's attempt, cut off before its end, put back (recover_attempts; round 12: any of the home's cut off).
RECOVER=0
PURGE=0
PAIR=1
RELAY_ONLY=""
BROWSER=""
DESKTOP=""
CLAIM=""
HANDOFF=""
ACCOUNT_URL="${NEB_ACCOUNT_URL:-https://account.nebulium.ai}"
# How far it got, and what to tell the account service if it stops here (the account mode only).
STEP=prepare
PROBLEM=internal
# (#277 round 9, 10, 11) The nightly upgrade (NEB_UPGRADE_NIGHTLY=1) is the runtime's own doing: it starts this on a quiet
# moment (nebulium/phone/nightly-installer.ts), and holds new calls back only from the home's stop to the commit (round
# 11, Codex 2): the download, the unpacking and the staging run with calls taken as usual. At the stop this asks for the
# hold (hold_get: <data>/nebulium/call-hold-ask.json, why "stop"), and the runtime answers on a quiet moment by holding
# new calls back and writing so to call-hold.json (the home, the attempt, its unit, the deadline, one line); a runtime
# started again meanwhile (crashed, restarted, the new version on trial) reads that file and holds them back too. This
# stops or restarts the home only with that hold in place (hold_ok: the file there, naming this home and this attempt,
# its deadline at least HOLD_MARGIN_S ahead), else, its answer not come within HOLD_WAIT_S, it is put off (busy) with
# nothing changed and the runtime tries again. Just before the new version starts its deadline is moved on HOLD_RENEW_S
# from then (hold_renew); not written, it is not started. (round 12, rules 2 and 3) A rollback stops a home only under
# the hold when that home runs (hold_back: one failed or inactive has no process and no call, and is put back at once);
# it asks again (why "rollback": given only with no call going on) and waits for that call to end, the new version
# serving it meanwhile, (round 15) ROLLBACK_WAIT_S at the most: a call lasting longer is cut then. Committed, put back
# or put off, it takes the file away (release_hold): calls are taken. Once the runtime has put its hold in place it
# never takes it back early (nightly-installer.ts): switched off after that, this upgrade still goes on to its end.
#   (round 11, Codex 1) One clock for both: the machine's own since its boot (UPTIME_FILE), the boot named in the file
# (BOOT_ID_FILE: a hold of another boot is none); the wall clock's deadline only where the runtime had no such clock.
# The runtime starts the nightly upgrade only with an installer that says this line (NIGHTLY_PROTOCOL).
NIGHTLY_PROTOCOL=hold-ask-2
NIGHTLY=0
[ "${NEB_UPGRADE_NIGHTLY:-}" != 1 ] || NIGHTLY=1
HOLD_MARGIN_S=300
HOLD_BACK_S=180
HOLD_RENEW_S=720
HOLD_WAIT_S=600
# (round 15) A rollback's wait for a call: well inside its unit's TimeoutStopSec=15min (runtime-care.ts), so --recover ends.
ROLLBACK_WAIT_S=600
# How long a new version may take to answer: under the hold put on calls just before its start (HOLD_RENEW_S), with what a
# rollback needs of it left over (HOLD_BACK_S).
START_WAIT_S=480
HOLD_FILE=""
HOLD_ASK=""
UPTIME_FILE=/proc/uptime
BOOT_ID_FILE=/proc/sys/kernel/random/boot_id
# The machine's boot, and the milliseconds since it (both as nightly-installer.ts reads them).
boot_id() {
  local id
  id="$(head -c 64 "$BOOT_ID_FILE" 2>/dev/null | tr -d '\n')" || return 1
  [[ "$id" =~ ^[0-9a-f-]{1,64}$ ]] || return 1
  echo "$id"
}
up_ms() {
  local up
  up="$(head -c 64 "$UPTIME_FILE" 2>/dev/null)" || return 1
  [[ "$up" =~ ^([0-9]{1,12})\.([0-9]{2}) ]] || return 1
  echo $(( 10#${BASH_REMATCH[1]} * 1000 + 10#${BASH_REMATCH[2]} * 10 ))
}
# The hold's line as the runtime wrote it, when it is this attempt's of this home (a link, or anything else, is not).
# (round 15) Only one the home's own user owns, as the runtime and hold_renew write it: one root's, say, is none.
hold_line() {
  local held
  [ -n "$HOLD_FILE" ] && [ -f "$HOLD_FILE" ] && [ ! -L "$HOLD_FILE" ] || return 1
  [ -n "$(find "$HOLD_FILE" -maxdepth 0 -user "$NAME" 2>/dev/null)" ] || return 1
  held="$(head -c 512 "$HOLD_FILE" 2>/dev/null)" || return 1
  [[ "$held" =~ \"home\":\"([^\"]*)\" ]] && [ "${BASH_REMATCH[1]}" = "$NAME" ] || return 1
  [[ "$held" =~ \"attempt\":([0-9]{1,16})[,}] ]] && [ "${BASH_REMATCH[1]}" = "${NEB_UPGRADE_ATTEMPT:-}" ] || return 1
  echo "$held"
}
# The hold in place for $1 seconds more (HOLD_MARGIN_S by default).
hold_ok() {
  [ "$NIGHTLY" -eq 1 ] || return 0
  local held margin="${1:-$HOLD_MARGIN_S}" until now
  held="$(hold_line)" || return 1
  if [[ "$held" =~ \"boot\":\"([0-9a-f-]{1,64})\" ]]; then
    [ "$(boot_id || true)" = "${BASH_REMATCH[1]}" ] || return 1
    [[ "$held" =~ \"upUntil\":([0-9]{1,16})[,}] ]] || return 1
    until="${BASH_REMATCH[1]}"
    now="$(up_ms)" || return 1
    # Its status said in so many words: bash 5.2 gives a bare return run from the EXIT trap (the rollback's) the trap's.
    [ $(( (until - now) / 1000 )) -ge "$margin" ] && return 0
    return 1
  fi
  [[ "$held" =~ \"until\":([0-9]{1,16})[,}] ]] || return 1
  until="${BASH_REMATCH[1]}"
  now="$(date +%s)" && [[ "$now" =~ ^[0-9]+$ ]] || return 1
  [ $((until / 1000 - now)) -ge "$margin" ]
}
# (round 11, Codex 2) The hold for $1 (stop, rollback), in place for $2 seconds more: asked of the runtime when it is not
# (the ask taken away again however it ends), its answer waited for HOLD_WAIT_S at the most.
hold_ask() {
  [ -n "$HOLD_ASK" ] || return 1
  { printf '{"home":"%s","attempt":%s,"unit":"%s-upgrade-%s","why":"%s"}\n' "$NAME" "${NEB_UPGRADE_ATTEMPT:-0}" "$NAME" "${NEB_UPGRADE_ATTEMPT:-0}" "$1" > "$HOLD_ASK.$$.tmp" \
    && chown "$NAME:$NAME" "$HOLD_ASK.$$.tmp" && chmod 600 "$HOLD_ASK.$$.tmp" && mv -f "$HOLD_ASK.$$.tmp" "$HOLD_ASK"; } 2>/dev/null || { rm -f "$HOLD_ASK.$$.tmp"; return 1; }
}
hold_get() {
  [ "$NIGHTLY" -eq 1 ] || return 0
  local waited=0
  ! hold_ok "$2" || return 0
  hold_ask "$1" || return 1
  say "waiting for the runtime to hold new calls back (a call going on ends first)"
  while [ "$waited" -lt "$HOLD_WAIT_S" ]; do
    sleep 1
    waited=$((waited + 1))
    if hold_ok "$2"; then rm -f "$HOLD_ASK"; return 0; fi
  done
  rm -f "$HOLD_ASK"
  return 1
}
# (round 12, rules 2 and 3) Before a rollback stops the home: the hold, only when the home runs (active, activating, any
# state but failed and inactive, one not read among them: it may have a call); one failed or inactive has no process and
# no call, and is put back at once. Asked for (why "rollback") and waited for while a call goes on, the new version
# serving it meanwhile; (round 15) ROLLBACK_WAIT_S at the most, then put back anyway, the call cut (said in one line).
# This run's unit cut off as it waits, --recover goes on with it, and so does the next installation (rule 4). The home
# stopping by itself meanwhile: nothing to wait for.
home_down() { case "$(systemctl is-active "$UNIT" 2>/dev/null || true)" in failed|inactive) return 0 ;; esac; return 1; }
hold_back() {
  [ "$NIGHTLY" -eq 1 ] || return 0
  local waited=0
  if home_down || hold_ok "$HOLD_BACK_S"; then return 0; fi
  say "waiting for a call going on to end before the version before is put back"
  until home_down || hold_ok "$HOLD_BACK_S"; do
    [ "$waited" -lt "$ROLLBACK_WAIT_S" ] || { echo "install.sh: a call still going on after $ROLLBACK_WAIT_S seconds: putting the version before back anyway (the call is cut)" >&2; break; }
    [ -f "$HOLD_ASK" ] || hold_ask rollback || true
    sleep 1
    waited=$((waited + 1))
  done
  rm -f "$HOLD_ASK"
}
# The home down (seen stopped) and the new version about to start (round 11: after the snapshot and the units): its start
# and checks get HOLD_RENEW_S under the hold from now, on both clocks (nothing of the home runs to read it meanwhile; the
# new version reads it as it starts). Never shortened. Not written: says so (1), and the run goes no further.
hold_renew() {
  [ "$NIGHTLY" -eq 1 ] || return 0
  local held unit boot up now line
  held="$(hold_line)" || return 1
  ! hold_ok "$HOLD_RENEW_S" || return 0
  [[ "$held" =~ \"unit\":\"([A-Za-z0-9@._-]{1,128})\" ]] || return 1
  unit="${BASH_REMATCH[1]}"
  now="$(date +%s)" && [[ "$now" =~ ^[0-9]+$ ]] || return 1
  line="{\"home\":\"$NAME\",\"attempt\":$NEB_UPGRADE_ATTEMPT,\"unit\":\"$unit\""
  if boot="$(boot_id)" && up="$(up_ms)"; then line="$line,\"boot\":\"$boot\",\"upUntil\":$((up + HOLD_RENEW_S * 1000))"; fi
  line="$line,\"until\":$(((now + HOLD_RENEW_S) * 1000))}"
  { printf '%s\n' "$line" > "$HOLD_FILE.$$.tmp" && chown "$NAME:$NAME" "$HOLD_FILE.$$.tmp" && chmod 600 "$HOLD_FILE.$$.tmp" && mv -f "$HOLD_FILE.$$.tmp" "$HOLD_FILE"; } 2>/dev/null || { rm -f "$HOLD_FILE.$$.tmp"; return 1; }
}
release_hold() {
  [ "$NIGHTLY" -eq 1 ] || return 0
  [ -z "$HOLD_ASK" ] || ! grep -q "\"attempt\":${NEB_UPGRADE_ATTEMPT:-x}[,}]" "$HOLD_ASK" 2>/dev/null || rm -f "$HOLD_ASK"
  hold_line >/dev/null || return 0
  rm -f "$HOLD_FILE"
}
# (round 11, Codex 3) How far this run has got, in its attempt's folder (state, numbers only), for --recover to put back
# what it changed should the run be cut off: its unit stopped or killed.
# (round 12, rule 4) marked says whether it was written: before the home is stopped, its unit put in place or the home
# started, the run goes no further when it was not (--recover would not know to put that back).
marked() {
  [ -n "${ATTEMPT:-}" ] && [ -d "$ATTEMPT" ] || return 0
  { printf 'ATTEMPT_ID=%s\nNIGHTLY=%s\nEXISTING=%s\nWAS_ACTIVE=%s\nSAME=%s\nSWAPPED=%s\nSTOP_ASKED=%s\nSTOPPED=%s\nUNIT_PUT=%s\nSTARTING=%s\nKEPT=%s\nENDED=%s\n' \
    "${NEB_UPGRADE_ATTEMPT:-0}" "$NIGHTLY" "${EXISTING:-0}" "${WAS_ACTIVE:-0}" "${SAME:-0}" "${SWAPPED:-0}" "${STOP_ASKED:-0}" "${STOPPED:-0}" "${UNIT_PUT:-0}" "${STARTING:-0}" "${KEPT:-0}" "${ENDED:-0}" \
    > "$ATTEMPT/state.tmp" && mv -f "$ATTEMPT/state.tmp" "$ATTEMPT/state"; } 2>/dev/null
}
mark() { marked || true; }

# Where a release comes from when no bundle is given. NEB_* variables point an installation at a mirror.
RELEASE_LIST="${NEB_RELEASE_LIST:-https://nebulium.ai/runtime/latest.txt}"
RELEASE_LIST_FALLBACK="${NEB_RELEASE_LIST_FALLBACK:-https://raw.githubusercontent.com/Layla-NL/nebulium-releases/main/latest.txt}"
DOWNLOAD_BASE="${NEB_DOWNLOAD_BASE:-https://dl.nebulium.ai/runtime}"
DOWNLOAD_FALLBACK="${NEB_DOWNLOAD_FALLBACK:-https://github.com/Layla-NL/nebulium-releases/releases/download}"
# The Agents' browser: Chrome for Testing as server/browser/chrome/install.ts pins it (nebulium/hands/install-browser.test.ts
# keeps the two the same), from our mirror first, then npmmirror (fast in mainland China), then Google.
CHROME_VERSION=153.0.8010.47
CHROME_PIN_x64="linux64 195709628 89778cbf7a852726b6f51649b2586b894c00737e81f8031733721560d21bbea7"
CHROME_PIN_arm64="linux-arm64 195919275 ef3d2fea85e675ba8e9a7894c0be4595e5130659a9ac95e04c6064ed09f411da"
BROWSER_MIRROR="${NEB_BROWSER_MIRROR:-https://dl.nebulium.ai/browser}"

die() { echo "install.sh: $*" >&2; exit 1; }
say() { echo "==> $*"; }
# The account mode tells the account service how far it got (fixed codes only); never fails the installation.
report() {
  [ -n "$CLAIM" ] && command -v curl >/dev/null 2>&1 || return 0
  curl -fsS --max-time 15 -o /dev/null -H 'content-type: application/json' \
    --data "{\"code\":\"$CLAIM\",\"step\":\"$1\"${2:+,\"problem\":\"$2\"}}" "$ACCOUNT_URL/v1/install/report" >/dev/null 2>&1 || true
}
# Waits for another apt (a machine just started runs its own updates), and reads the package lists first when this
# image came without them.
apt_install() {
  DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq "$@" >/dev/null 2>&1 \
    || { apt-get -o DPkg::Lock::Timeout=600 update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq "$@" >/dev/null; }
}
# A failing step and what the app is to say about it.
step() { STEP="$1"; PROBLEM="${2:-internal}"; }

# >>> download (install-download.test.ts runs this block; here, above the root helper's entry, for --host-prep too)
# (#358) A download into $2 (the rest: curl's own arguments), its progress said each second when the address tells its
# size. One connection from mainland China gets a fraction of what the line gives, so a big file whose server gives
# parts of it (Accept-Ranges, its size known) comes in DOWNLOAD_PARTS parts at once; anything wrong with that, and it
# comes over one connection as before, curl's own exit status kept. What it hashes to is for the caller to check, whole.
DOWNLOAD_PARTS=6
DOWNLOAD_PARTS_FROM=$((6 * 1024 * 1024))
DOWNLOAD_DIR=""
DOWNLOAD_OUT=""
DOWNLOAD_GUARD=""
# Whether the last download came in parts; 1 in DOWNLOAD_ONE: over one connection, whatever the server gives.
DOWNLOAD_CAME_IN_PARTS=0
DOWNLOAD_ONE=0
# (#362) A pinned file's source (fetch_pinned) slower than this many bytes a second, for this many seconds, is given up.
DOWNLOAD_SLOW=51200
DOWNLOAD_SLOW_S=60
# The phone's upgrade stage, for the bundle only: Chrome and podman come after it, and would set the stage back.
download_says() { [ "${DOWNLOAD_PINNED:-0}" -eq 1 ] || progress "$@"; }
# (#362) A file of a known size and hash into $1, from the first of the addresses ($4 on) that has it: 0, or 1 with
# nothing left there. The locals are what download_right and the rest read while it runs: the bundle's own SHA256 stays.
fetch_pinned() { # out bytes sha256 url...
  local out=$1 bytes=$2 SHA256=$3 DOWNLOAD_PINNED=1 url how
  shift 3
  how=(-fsSL --retry 2 --connect-timeout 20 --speed-limit "$DOWNLOAD_SLOW" --speed-time "$DOWNLOAD_SLOW_S")
  for url in "$@"; do
    rm -f "$out"
    # Another size is another file: not worth asking for again over one connection (download_right).
    if download_with_progress "$url" "$out" "${how[@]}" 2>/dev/null && [ "$(download_size "$out")" -eq "$bytes" ] \
       && download_right "$url" "$out" "${how[@]}" 2>/dev/null; then return 0; fi
  done
  rm -f "$out"
  return 1
}
download_with_progress() {
  local url=$1 out=$2 about total ranges etag code=0
  shift 2
  DOWNLOAD_CAME_IN_PARTS=0
  # After redirects (the last answer's): the size, whether it gives parts, and the ETag.
  about="$(curl -fsIL --connect-timeout 10 --max-time 15 "$url" 2>/dev/null | tr -d '\r' | awk '
    tolower($1) ~ /^http\// { n = ""; r = ""; e = "" } tolower($1) == "content-length:" { n = $2 } tolower($1) == "accept-ranges:" { r = tolower($2) }
    tolower($1) == "etag:" { e = $0; sub(/^[^:]*:[ \t]*/, "", e) } END { print n; print r; print e }' || true)"
  { read -r total || true; read -r ranges || true; read -r etag || true; } <<<"$about"
  [[ "$total" =~ ^[1-9][0-9]{0,14}$ ]] || total=0
  download_says downloading
  DOWNLOAD_DIR="$out.parts"
  DOWNLOAD_OUT="$out"
  rm -rf "$DOWNLOAD_DIR"
  mkdir "$DOWNLOAD_DIR" || return 1
  # Stopped on the way (Ctrl-C, a kill): what it started and what it wrote go with it. Ctrl-C does not reach a program
  # started with &, so it is stopped here.
  trap 'download_cut; exit 129' HUP
  trap 'download_cut; exit 130' INT
  trap 'download_cut; exit 143' TERM
  download_guard &
  DOWNLOAD_GUARD=$!
  if [ "$DOWNLOAD_ONE" -eq 0 ] && [ "$ranges" = bytes ] && [ "$total" -ge "$DOWNLOAD_PARTS_FROM" ] && download_room "$total"; then
    if download_in_parts "$url" "$out" "$total" "$etag"; then
      DOWNLOAD_CAME_IN_PARTS=1
    else
      download_curls_stop
      rm -f "$DOWNLOAD_DIR"/part.* "$out"
      download_one_said
      download_whole "$url" "$out" "$total" "$@" || code=$?
    fi
  else
    download_whole "$url" "$out" "$total" "$@" || code=$?
  fi
  download_stop
  trap - HUP INT TERM
  return "$code"
}
download_one_said() {
  echo "    分段下载没有成功，改用单条连接重新下载，会慢一些。"
  echo "    Downloading in parts did not work; downloading again over one connection, which is slower."
}
# Whether the file just downloaded ($2, from $1; the rest: curl's own arguments) hashes to SHA256. One that came in parts
# and does not (parts of two versions from a cache, say) comes once more from the same address over one connection first.
download_right() {
  local url=$1 out=$2 code=0
  shift 2
  [[ "$SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
  download_says verifying
  ! echo "$SHA256  $out" | sha256sum -c - >/dev/null 2>&1 || return 0
  [ "$DOWNLOAD_CAME_IN_PARTS" -eq 1 ] || return 1
  download_one_said
  rm -f "$out"
  DOWNLOAD_ONE=1
  download_with_progress "$url" "$out" "$@" || code=$?
  DOWNLOAD_ONE=0
  [ "$code" -eq 0 ] || return "$code"
  download_says verifying
  echo "$SHA256  $out" | sha256sum -c - >/dev/null 2>&1
}
# A curl just started ($2) written down ($1) for whatever stops it (download_curls_stop); not written, stopped here (1).
download_started() {
  { echo "$2" > "$DOWNLOAD_DIR/$1"; } 2>/dev/null && return 0
  kill "$2" 2>/dev/null || true
  wait "$2" 2>/dev/null || true
  return 1
}
# The file over one connection.
download_whole() { # url out total, then curl's arguments
  local url=$1 out=$2 total=$3 pid
  shift 3
  curl "$@" -o "$out" "$url" &
  pid=$!
  download_started pid.0 "$pid" || return 1
  while [ "$total" -gt 0 ] && kill -0 "$pid" 2>/dev/null; do
    download_says downloading "$(download_share "$(download_size "$out")" "$total")"
    sleep 1
  done
  wait "$pid"
}
# The file in parts, each its own curl into its own file, put together at the end. A part broken off, or stalled for
# half a minute, goes on from the byte it had; one that brings nothing five times running (some twenty seconds), or is
# not the part asked for, ends it (1), and so does a pinned file's source too slow in all (its share, once some parts are
# done: the last one alone is not to be held to the speed of six). What it writes is DOWNLOAD_DIR's.
download_in_parts() { # url out total etag
  local url=$1 out=$2 total=$3 etag=$4 dir="$DOWNLOAD_DIR" each i from want size sum left tenth said=0 mb=$((1024 * 1024)) look=0
  local pid=() was=() tries=() nothing=() after=() when=() had=()
  each=$(((total + DOWNLOAD_PARTS - 1) / DOWNLOAD_PARTS))
  echo "    分 $DOWNLOAD_PARTS 段同时下载，共 $((total / mb)) MB"
  echo "    Downloading in $DOWNLOAD_PARTS parts at once, $((total / mb)) MB in all"
  for ((i = 0; i < DOWNLOAD_PARTS; i++)); do
    : > "$dir/part.$i" || return 1
    pid[i]=""; was[i]=0; tries[i]=0; nothing[i]=0; after[i]=0
  done
  while :; do
    sum=0; left=0
    for ((i = 0; i < DOWNLOAD_PARTS; i++)); do
      from=$((i * each)); want=$each
      [ $((from + want)) -le "$total" ] || want=$((total - from))
      if [ -n "${pid[i]}" ] && ! kill -0 "${pid[i]}" 2>/dev/null; then
        wait "${pid[i]}" 2>/dev/null || true
        pid[i]=""
        rm -f "$dir/pid.$i"
        download_part_right "$dir/head.$i" "bytes $((from + was[i]))-$((from + want - 1))/$total" "$etag" || return 1
        size="$(download_size "$dir/part.$i")"
        if [ "$size" -gt "${was[i]}" ]; then nothing[i]=0; else nothing[i]=$((nothing[i] + 1)); after[i]=$((SECONDS + 2 * nothing[i])); fi
        [ "${nothing[i]}" -lt 5 ] && [ "${tries[i]}" -lt 50 ] || return 1
      fi
      size="$(download_size "$dir/part.$i")"
      [ "$size" -le "$want" ] || return 1
      sum=$((sum + size))
      if [ -n "${pid[i]}" ]; then left=$((left + 1)); continue; fi
      [ "$size" -lt "$want" ] || continue
      left=$((left + 1))
      [ "$SECONDS" -ge "${after[i]}" ] || continue
      was[i]=$size; tries[i]=$((tries[i] + 1))
      : > "$dir/head.$i" || return 1
      # No --retry of curl's own: it would write the part again after what it had. --max-filesize: a server that answers
      # with the whole file is stopped before it is written.
      curl -fsSL --connect-timeout 20 --speed-limit 1024 --speed-time 30 --suppress-connect-headers --max-filesize $((want - size)) \
        -D "$dir/head.$i" -r "$((from + size))-$((from + want - 1))" "$url" >> "$dir/part.$i" 2>/dev/null &
      pid[i]=$!
      download_started "pid.$i" "${pid[i]}" || return 1
    done
    download_says downloading "$(download_share "$sum" "$total")"
    tenth=$((sum * 10 / total))
    if [ "$tenth" -gt "$said" ]; then said=$tenth; printf '    %3d%%  %d / %d MB\n' $((tenth * 10)) $((sum / mb)) $((total / mb)); fi
    [ "$left" -gt 0 ] || break
    if [ "${DOWNLOAD_PINNED:-0}" -eq 1 ]; then
      # Each second against what there was DOWNLOAD_SLOW_S before it (the latest look at least that old).
      when+=("$SECONDS"); had+=("$sum")
      while [ $((SECONDS - ${when[look + 1]:-SECONDS})) -ge "$DOWNLOAD_SLOW_S" ]; do look=$((look + 1)); done
      from=$((SECONDS - when[look]))
      [ "$from" -lt "$DOWNLOAD_SLOW_S" ] || [ $((sum - had[look])) -ge $((DOWNLOAD_SLOW * left / DOWNLOAD_PARTS * from)) ] || return 1
    fi
    sleep 1
  done
  # Put together in the first part's own file, each taken away once added: one part more on the disk at the most.
  for ((i = 1; i < DOWNLOAD_PARTS; i++)); do
    cat "$dir/part.$i" >> "$dir/part.0" && rm -f "$dir/part.$i" || return 1
  done
  [ "$(download_size "$dir/part.0")" -eq "$total" ] || return 1
  mv -f "$dir/part.0" "$out"
}
# Whether an answer (its headers in $1) was the part asked for ($2, a Content-Range) of the same file ($3, its ETag, when
# known), or none at all that says otherwise (no answer, a server busy): the part can go on. 1: another file, or all of it.
download_part_right() {
  tr -d '\r' < "$1" | WANT="$2" ETAG="$3" awk '
    function weak(tag) { sub(/^W\//, "", tag); return tag }
    tolower($1) ~ /^http\// { code = $2; r = ""; e = "" }
    tolower($1) == "content-range:" { r = $0; sub(/^[^:]*:[ \t]*/, "", r) } tolower($1) == "etag:" { e = $0; sub(/^[^:]*:[ \t]*/, "", e) }
    END {
      if (code == 206) exit !(r == ENVIRON["WANT"] && (e == "" || ENVIRON["ETAG"] == "" || weak(e) == weak(ENVIRON["ETAG"])))
      exit !(code == "" || code ~ /^(1..|3..|408|425|429|5..)$/)
    }'
}
# Room for the file and, as its parts are put together, for one of them more; what comes after (unpacking it) needs far
# more than that part, so nothing else asks for more room than before.
download_room() {
  local free
  free="$(df -Pk "$DOWNLOAD_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
  [[ "$free" =~ ^[0-9]+$ ]] && [ "$free" -gt $((($1 + $1 / DOWNLOAD_PARTS) / 1024 + 1)) ]
}
download_size() {
  local size
  size="$(wc -c 2>/dev/null < "$1" | tr -d " " || true)"
  echo "${size:-0}"
}
download_share() { awk -v s="$1" -v t="$2" 'BEGIN { p = s / t; if (p > 1) p = 1; printf "%.3f", p }'; }
download_curls_stop() {
  local file pid
  for file in "$DOWNLOAD_DIR"/pid.*; do
    pid="$(cat "$file" 2>/dev/null || true)"
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$file"
  done
}
# Stopped on the way: the file goes, and the folder made for a pinned one (the bundle's is finish's to clear).
download_cut() { download_stop; rm -f "$DOWNLOAD_OUT"; [ "${DOWNLOAD_PINNED:-0}" -eq 0 ] || rmdir "$(dirname "$DOWNLOAD_OUT")" 2>/dev/null || true; }
download_stop() {
  [ -n "$DOWNLOAD_DIR" ] || return 0
  if [ -n "$DOWNLOAD_GUARD" ]; then kill "$DOWNLOAD_GUARD" 2>/dev/null || true; wait "$DOWNLOAD_GUARD" 2>/dev/null || true; fi
  download_curls_stop
  rm -rf "$DOWNLOAD_DIR"
  DOWNLOAD_DIR=""; DOWNLOAD_GUARD=""
}
# Beside a download: this installer killed outright (nothing of it left to clean up), its curls and its half-made files go.
download_guard() {
  exec </dev/null >/dev/null 2>&1 9>&-
  set +e
  while kill -0 "$$"; do sleep 1; done
  download_curls_stop
  rm -rf "$DOWNLOAD_DIR" "$DOWNLOAD_OUT"
  rmdir "$(dirname "$DOWNLOAD_OUT")"
}
# <<< download

# >>> browser-host (nebulium/hands/install-browser.test.ts runs this block alone, with a stand-in apt)
# The system packages the Agents' browser needs (nebulium/hands/host-packages.ts BROWSER_HOST_PACKAGES, the test keeps
# the two the same): Chrome's libraries and fonts, xvfb (the virtual screen Chrome runs headed on, 2026-12-11), and
# unzip. Each entry is the names to try in order (Ubuntu 24.04 and Debian 13 renamed some with t64). It is also all
# that --host-prep ever installs.
BROWSER_PACKAGES=(
  "libnss3" "libglib2.0-0t64 libglib2.0-0" "libatk1.0-0t64 libatk1.0-0" "libatk-bridge2.0-0t64 libatk-bridge2.0-0"
  "libatspi2.0-0t64 libatspi2.0-0" "libdbus-1-3" "libx11-6" "libxcb1" "libxcomposite1" "libxdamage1" "libxext6"
  "libxfixes3" "libxrandr2" "libxkbcommon0" "libgbm1" "libasound2t64 libasound2" "libexpat1"
  "fonts-liberation" "fonts-noto-color-emoji" "fonts-noto-cjk" "libcups2t64 libcups2" "libcairo2" "libpango-1.0-0" "xvfb" "unzip"
)
BROWSER_PACKAGES_FAILED=""
APT_READ=0
# The package lists, read once per run (a new machine's can be old); going on with old ones when that fails.
apt_lists_read() {
  [ "$APT_READ" = 1 ] && return 0
  APT_READ=1
  say "reading the package lists"
  LC_ALL=C apt-get -o DPkg::Lock::Timeout=600 update -qq || echo "install.sh: apt-get update did not finish; going on with the lists this server has" >&2
}
# Reads the package lists first (a new machine's can be old), picks for each entry the first name apt knows, and
# installs them together, or one at a time when together fails. What apt says goes to the log; nothing is hidden.
# No pipeline here ends in a test that stops reading early: under pipefail that turns a found name into a missing one.
browser_libraries() {
  BROWSER_PACKAGES_FAILED=""
  command -v apt-get >/dev/null 2>&1 || { echo "install.sh: no apt here: install Chrome's libraries with this system's package manager" >&2; return 1; }
  apt_lists_read
  local wanted="" unknown="" entry name found
  for entry in "${BROWSER_PACKAGES[@]}"; do
    found=""
    for name in $entry; do
      if LC_ALL=C apt-cache show "$name" >/dev/null 2>&1; then found="$name"; break; fi
    done
    if [ -n "$found" ]; then wanted="$wanted $found"; else unknown="$unknown $entry"; fi
  done
  [ -z "$unknown" ] || echo "install.sh: apt knows none of these names here:$unknown" >&2
  [ -n "$wanted" ] || { BROWSER_PACKAGES_FAILED="${unknown# }"; return 1; }
  say "installing the browser's system packages:$wanted"
  # shellcheck disable=SC2086 # the names are words of our own list
  if LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq $wanted; then
    BROWSER_PACKAGES_FAILED="${unknown# }"
    [ -z "$unknown" ] && return 0
    return 1
  fi
  echo "install.sh: installing them together failed (apt said why above); trying one at a time" >&2
  local failed="$unknown"
  for name in $wanted; do
    LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq "$name" || failed="$failed $name"
  done
  BROWSER_PACKAGES_FAILED="${failed# }"
  [ -z "$failed" ]
}
# The libraries a program still cannot load, by name, on one line (empty: none).
browser_missing_libraries() {
  [ -x "$1" ] || return 0
  local listed
  listed="$(LC_ALL=C ldd "$1" 2>/dev/null || true)"
  awk '/=> not found/ { printf "%s%s", sep, $1; sep = " " }' <<<"$listed"
}
# What runs the Agent's own desktop (the base's Local VM) as the home's user, rootless: a pinned podman of our own
# (podman-static, nebulium/hands/desktop-image.ts PODMAN_STATIC keeps the same pins) in <prefix>/podman for the home
# alone (the system's podman, if any, is not touched), uidmap and dbus-user-session from apt, subordinate ids, a user
# manager kept running (lingering) with memory, pids and cpu delegated to it, and on Ubuntu 23.10+ an AppArmor rule
# for that one podman. It is also all that --host-prep's desktop-host does.
DESKTOP_PODMAN_VERSION=5.8.11
DESKTOP_PODMAN_x64="podman-linux-amd64.tar.gz 34395765 52803062a9669ac11c2ab4666bc9ec84c53b940e0228c8a651ecf9926ec16486"
DESKTOP_PODMAN_arm64="podman-linux-arm64.tar.gz 31366062 22cc129e8dc29d0c6b27fe546beb1819d5af7b7f31de94f141c9c8fe74bff5ea"
DESKTOP_MIRROR="${NEB_DESKTOP_MIRROR:-https://dl.nebulium.ai}"
DESKTOP_PACKAGES=(uidmap dbus-user-session)
DESKTOP_FAILED=""
desktop_podman() { # prefix: the pinned podman in <prefix>/podman, and its containers.conf
  local prefix="$1" asset bytes sha arch work home="$1/podman"
  case "$(uname -m)" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) return 1 ;; esac
  if [ "$arch" = x64 ]; then read -r asset bytes sha <<<"$DESKTOP_PODMAN_x64"; else read -r asset bytes sha <<<"$DESKTOP_PODMAN_arm64"; fi
  if [ "$(cat "$home/.sha256" 2>/dev/null)" != "$sha" ] || [ ! -x "$home/usr/local/bin/podman" ]; then
    work="$(mktemp -d "$prefix/.podman.XXXXXX")" || return 1
    say "downloading podman $DESKTOP_PODMAN_VERSION for the Agents' own desktop (about 35 MB)"
    fetch_pinned "$work/podman.tar.gz" "$bytes" "$sha" "$DESKTOP_MIRROR/desktop/podman/$DESKTOP_PODMAN_VERSION/$asset" \
      "https://github.com/mgoltzsche/podman-static/releases/download/v$DESKTOP_PODMAN_VERSION/$asset" || { rm -rf "$work"; echo "install.sh: podman could not be downloaded from any source" >&2; return 1; }
    if ! tar -xzf "$work/podman.tar.gz" -C "$work" --no-same-owner || [ ! -x "$work/${asset%.tar.gz}/usr/local/bin/podman" ]; then rm -rf "$work"; return 1; fi
    printf '%s\n' "$sha" > "$work/${asset%.tar.gz}/.sha256"
    chown -R root:root "$work/${asset%.tar.gz}" && chmod -R go-w "$work/${asset%.tar.gz}" && rm -rf "$home" && mv "$work/${asset%.tar.gz}" "$home" || { rm -rf "$work"; return 1; }
    rm -rf "$work"
  fi
  # The home's podman finds its helpers and runtime here, and leaves cgroups to the user's own manager.
  printf '%s\n' "# Written by the Nebulium installer for the home's own podman." "[containers]" \
    "seccomp_profile = \"$home/etc/containers/seccomp.json\"" "[engine]" "cgroup_manager = \"systemd\"" \
    "helper_binaries_dir = [\"$home/usr/local/lib/podman\", \"$home/usr/local/bin\", \"$home/usr/local/libexec/podman\"]" \
    "conmon_path = [\"$home/usr/local/lib/podman/conmon\"]" "runtime = \"runc\"" "[engine.runtimes]" "runc = [\"$home/usr/local/bin/runc\"]" "crun = [\"$home/usr/local/bin/crun\"]" \
    "[network]" "default_rootless_network_cmd = \"pasta\"" > "$home/containers.conf" && chmod 644 "$home/containers.conf" || return 1
  # What the home runs as `podman` (its unit's PATH finds this first): this podman, with its settings and its user's
  # runtime folder, which a system service is not given (without it podman does not answer, and Docker would be taken).
  mkdir -p "$home/bin" && printf '%s\n' "#!/bin/sh" "# Written by the Nebulium installer: the home's own podman." \
    ': "${XDG_RUNTIME_DIR:=/run/user/$(id -u)}"' "export XDG_RUNTIME_DIR" \
    "export CONTAINERS_CONF=\"\${CONTAINERS_CONF:-$home/containers.conf}\"" \
    "exec \"$home/usr/local/bin/podman\" \"\$@\"" > "$home/bin/podman" && chmod 755 "$home/bin/podman"
}
desktop_subids() { # user: subordinate ids for the user's containers, in a range no one else has
  local user="$1" start uids="${SUBUID_FILE:-/etc/subuid}" gids="${SUBGID_FILE:-/etc/subgid}"
  if grep -q "^$user:" "$uids" 2>/dev/null && grep -q "^$user:" "$gids" 2>/dev/null; then return 0; fi
  start="$(awk -F: '{ end = $2 + $3; if (end > most) most = end } END { print most + 0 }' "$uids" "$gids" 2>/dev/null || echo 0)"
  [ "${start:-0}" -ge 100000 ] || start=100000
  if [ -z "${SUBUID_FILE:-}" ] && usermod --add-subuids "$start-$((start + 65535))" --add-subgids "$start-$((start + 65535))" "$user" 2>/dev/null; then return 0; fi
  grep -q "^$user:" "$uids" 2>/dev/null || echo "$user:$start:65536" >> "$uids"
  grep -q "^$user:" "$gids" 2>/dev/null || echo "$user:$start:65536" >> "$gids"
}
desktop_user_manager() { # user: a user manager kept running, with the cgroup controllers a desktop's limits need
  local user="$1" uid dropin
  uid="$(id -u "$user")" || return 1
  dropin="/etc/systemd/system/user@$uid.service.d/nebulium-delegate.conf"
  if [ ! -f "$dropin" ]; then
    mkdir -p "$(dirname "$dropin")" && printf '%s\n' "# Written by the Nebulium installer: the home's desktops are limited by these." "[Service]" "Delegate=cpu cpuset io memory pids" > "$dropin" || return 1
    systemctl daemon-reload || true
    if systemctl is-active --quiet "user@$uid.service"; then systemctl restart "user@$uid.service" || true; fi
  fi
  loginctl enable-linger "$user" || return 1
  local tries=0
  until [ -S "/run/user/$uid/bus" ] || [ "$tries" -ge 20 ]; do sleep 1; tries=$((tries + 1)); done
  [ -S "/run/user/$uid/bus" ] || { echo "install.sh: the user manager of $user has no bus (dbus-user-session missing?)" >&2; return 1; }
}
desktop_sandbox_rule() { # prefix name: Ubuntu 23.10+ lets that one podman make its user namespace
  [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = 1 ] || return 0
  command -v apparmor_parser >/dev/null 2>&1 || return 1
  local file="/etc/apparmor.d/nebulium-podman-$2"
  printf '%s\n' "# Written by the Nebulium installer: lets its own podman make a user namespace." "abi <abi/4.0>," "include <tunables/global>" "" \
    "profile nebulium-podman-$2 $1/podman/usr/local/bin/podman flags=(unconfined) {" "  userns," "}" > "$file" || return 1
  apparmor_parser -r "$file" >/dev/null 2>&1 || { rm -f "$file"; return 1; }
}
desktop_user_config() { # user prefix: the user's own containers settings, beside a system that may have none
  # (podman-static's README puts its policy.json in /etc/containers; the system's is not ours to write). Rootless podman
  # reads ~/.config/containers first, for every load, pull and run. A file the user put there is kept.
  local user="$1" prefix="$2" home folder
  home="$(getent passwd "$user" | cut -d: -f6)"
  [ -n "$home" ] && [ -d "$home" ] || return 1
  folder="$home/.config/containers"
  install -d -o "$user" -g "$(id -gn "$user")" -m 700 "$home/.config" "$folder" || return 1
  if [ ! -e "$folder/policy.json" ]; then
    # The home loads only images it has checked against their pins itself (nebulium/hands/desktop-image.ts) and pulls
    # none: no signature is there to check, as in the policy podman-static ships.
    if [ -f "$prefix/podman/etc/containers/policy.json" ]; then cp "$prefix/podman/etc/containers/policy.json" "$folder/policy.json" || return 1
    else printf '%s\n' '{ "default": [{ "type": "insecureAcceptAnything" }] }' > "$folder/policy.json" || return 1; fi
  fi
  # No registry to search a short name in: a name the base gives is always whole (localhost/…).
  [ -e "$folder/registries.conf" ] || printf '%s\n' "# Written by the Nebulium installer." "unqualified-search-registries = []" > "$folder/registries.conf" || return 1
  chown "$user:$(id -gn "$user")" "$folder/policy.json" "$folder/registries.conf" && chmod 644 "$folder/policy.json" "$folder/registries.conf"
}
desktop_self_check() { # user prefix: as the runtime will, through the wrapper with only what the unit gives it, from /:
  # the runtime answers; an image loads (the policy, the storage); a container runs under the base's own flags (runc,
  # the user namespace, pasta for its port), on a root of one static program podman-static brings; and its memory and
  # process caps are really in its cgroup. What fails is added to DESKTOP_FAILED as check-info, check-load, check-run or
  # check-limits, with podman's own words in the log.
  local user="$1" prefix="$2" uid home work arch
  uid="$(id -u "$user")" || return 1
  home="$(getent passwd "$user" | cut -d: -f6)"
  as_home() { (cd / && runuser -u "$user" -- env -u XDG_RUNTIME_DIR HOME="$home" DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" "$prefix/podman/bin/podman" "$@"); }
  if ! as_home info --format '{{.Host.CgroupManager}} {{.Host.CgroupControllers}}'; then DESKTOP_FAILED="$DESKTOP_FAILED check-info"; return 1; fi
  work="$(mktemp -d /tmp/nebulium-desktop-check.XXXXXX)" || return 1
  case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; *) arch=amd64 ;; esac
  desktop_check_image "$work" "$arch" || { rm -rf "$work"; return 1; }
  mkdir -p "$work/root/proc" "$work/root/dev" "$work/root/sys" "$work/root/etc" "$work/root/tmp" "$work/root/run"
  printf 'root:x:0:0:root:/:/catatonit\n' > "$work/root/etc/passwd"; printf 'root:x:0:\n' > "$work/root/etc/group"
  cp "$prefix/podman/usr/local/lib/podman/catatonit" "$work/root/catatonit" 2>/dev/null || true
  chown -R "$user:" "$work"; chmod 755 "$work"
  if as_home load -i "$work/check.tar"; then as_home rmi localhost/nebulium-check:1 >/dev/null || true
  else DESKTOP_FAILED="$DESKTOP_FAILED check-load"; fi
  local name="nebulium-check-$$" group memory pids old
  # A check container an earlier run left behind (one whose start failed after it was made) goes first.
  for old in $(as_home ps -a --filter name=^nebulium-check- --format '{{.Names}}' 2>/dev/null); do as_home rm -f -t 0 "$old" >/dev/null 2>&1 || true; done
  # catatonit -P waits, so the caps can be read off the running container before it is removed.
  if [ ! -x "$work/root/catatonit" ] || ! as_home run -d --name "$name" --userns keep-id:uid=1000,gid=1000 --user 0:0 \
      --memory 64m --memory-swap 64m --pids-limit 64 --cap-drop ALL --cap-add SETUID --cap-add SETGID -p 127.0.0.1::6901 --rootfs "$work/root" /catatonit -P; then
    DESKTOP_FAILED="$DESKTOP_FAILED check-run"
  else
    group="$(as_home inspect --format '{{.State.CgroupPath}}' "$name" 2>/dev/null || true)"
    memory="$(cat "${CGROUP_ROOT:-/sys/fs/cgroup}$group/memory.max" 2>/dev/null || cat "${CGROUP_ROOT:-/sys/fs/cgroup}$group/container/memory.max" 2>/dev/null || echo none)"
    pids="$(cat "${CGROUP_ROOT:-/sys/fs/cgroup}$group/pids.max" 2>/dev/null || cat "${CGROUP_ROOT:-/sys/fs/cgroup}$group/container/pids.max" 2>/dev/null || echo none)"
    if [ "$memory" = 67108864 ] && [ "$pids" = 64 ]; then say "the desktop's caps hold (memory.max $memory, pids.max $pids)"
    else echo "install.sh: the container's caps are not in its cgroup (${group:-no cgroup}: memory.max $memory, pids.max $pids)" >&2; DESKTOP_FAILED="$DESKTOP_FAILED check-limits"; fi
  fi
  # Removed whether it ran or not: a start that fails can still leave the container made.
  as_home rm -f -t 0 "$name" >/dev/null 2>&1 || true
  rm -rf "$work"
  [ -z "${DESKTOP_FAILED# }" ]
}
desktop_check_image() { # folder arch: the smallest image podman loads, a docker archive of one empty layer
  local folder="$1" arch="$2" diff
  tar -cf "$folder/layer.tar" -T /dev/null || return 1
  diff="sha256:$(sha256sum "$folder/layer.tar" | cut -d' ' -f1)"
  printf '{"architecture":"%s","os":"linux","config":{},"rootfs":{"type":"layers","diff_ids":["%s"]}}\n' "$arch" "$diff" > "$folder/config.json" || return 1
  printf '[{"Config":"config.json","RepoTags":["localhost/nebulium-check:1"],"Layers":["layer.tar"]}]\n' > "$folder/manifest.json" || return 1
  tar -cf "$folder/check.tar" -C "$folder" manifest.json config.json layer.tar
}
desktop_host_setup() { # user prefix name: each part on its own; what failed is in DESKTOP_FAILED
  local user="$1" prefix="$2" name="$3"
  DESKTOP_FAILED=""
  if command -v apt-get >/dev/null 2>&1; then
    apt_lists_read
    LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 install -y -qq "${DESKTOP_PACKAGES[@]}" || DESKTOP_FAILED="$DESKTOP_FAILED packages"
  else
    DESKTOP_FAILED="$DESKTOP_FAILED packages"
  fi
  desktop_podman "$prefix" || DESKTOP_FAILED="$DESKTOP_FAILED podman"
  desktop_user_config "$user" "$prefix" || DESKTOP_FAILED="$DESKTOP_FAILED config"
  desktop_subids "$user" || DESKTOP_FAILED="$DESKTOP_FAILED subids"
  desktop_user_manager "$user" || DESKTOP_FAILED="$DESKTOP_FAILED user-manager"
  desktop_sandbox_rule "$prefix" "$name" || DESKTOP_FAILED="$DESKTOP_FAILED apparmor"
  # The home's own user runs the runtime's own checks (this script may run in /root, where that user may not look).
  [ -n "$DESKTOP_FAILED" ] || desktop_self_check "$user" "$prefix" || true
  DESKTOP_FAILED="${DESKTOP_FAILED# }"
  desktop_check_written "$name"
  [ -z "$DESKTOP_FAILED" ]
}
# The checks' answer for the home (nebulium/hands/computer.ts), root's to write and the home's group's to read:
# state=ok or failed, what failed, when.
desktop_check_written() { # name
  local file="${DESKTOP_CHECK_FILE:-}" tmp
  [ -n "$file" ] && [ -d "$(dirname "$file")" ] || return 0
  tmp="$(mktemp "$(dirname "$file")/.desktop-check.XXXXXX")" || return 0
  printf 'state=%s\nfailed=%s\nat=%s\n' "$([ -z "$DESKTOP_FAILED" ] && echo ok || echo failed)" "$DESKTOP_FAILED" "$(date +%s)" > "$tmp" \
    && chmod 640 "$tmp" && { chgrp "$1" "$tmp" 2>/dev/null || true; } && mv -f "$tmp" "$file" || rm -f "$tmp"
}
remove_desktop_host() { # name prefix: what desktop_host_setup set up for this home's user (the subordinate ids go with the user)
  local name="$1" uid
  uid="$(id -u "$name" 2>/dev/null || true)"
  loginctl disable-linger "$name" >/dev/null 2>&1 || true
  if [ -n "$uid" ]; then rm -f "/etc/systemd/system/user@$uid.service.d/nebulium-delegate.conf"; rmdir "/etc/systemd/system/user@$uid.service.d" 2>/dev/null || true; fi
  if [ -f "/etc/apparmor.d/nebulium-podman-$name" ]; then apparmor_parser -R "/etc/apparmor.d/nebulium-podman-$name" >/dev/null 2>&1 || true; rm -f "/etc/apparmor.d/nebulium-podman-$name"; fi
}
# --host-prep: the root helper's one job, started by <name>-host-prep.path when the home writes its request file. The
# request is one line, "browser-libraries <id>", "desktop-host <id>" (only where the desktop was not turned off) or
# "tailscale-helper <id>" (tailscale_helper_write, for a home upgraded by an older installer), "auto-upgrade-timer <id>"
# (auto_upgrade_timer_write, likewise); anything else is ignored. It names no package and no command: what is done is the lists and steps
# above. The answer goes into a root-owned file the home's group may read.
host_prep_run() {
  local request="$1" result="$2" group="$3" chrome="$4" prefix="${5:-}" desktop="${6:-0}" line="" kind="" id="-" state="refused" missing="" failed="" tmp
  if [ -f "$request" ] && [ ! -L "$request" ]; then line="$(head -c 200 -- "$request" 2>/dev/null | head -n 1)"; fi
  case "$line" in
    "browser-libraries "*) kind=browser; id="${line#browser-libraries }" ;;
    "desktop-host "*) kind=desktop; id="${line#desktop-host }" ;;
    "tailscale-helper "*) kind=tailscale; id="${line#tailscale-helper }" ;;
    "auto-upgrade-timer "*) kind=autoupgrade; id="${line#auto-upgrade-timer }" ;;
  esac
  [ "$kind" != desktop ] || { [ "$desktop" = 1 ] && [ -n "$prefix" ]; } || kind=""
  if [ -n "$kind" ] && [[ "$id" =~ ^[a-z0-9]{8,32}$ ]]; then
    if [ "$kind" = tailscale ]; then
      # A home upgraded by an installer that had no Tailscale helper yet: the same units an installation writes.
      say "the home asked for its Tailscale helper (request $id)"
      if tailscale_helper_write "$(manifest_value PORT)" && systemctl daemon-reload && systemctl enable --now --quiet "$TAILSCALE_UNIT.path"; then state=done; else state=failed; fi
    elif [ "$kind" = autoupgrade ]; then
      # A home upgraded by an installer that had no nightly upgrade yet: the same timer an installation writes.
      say "the home asked for its nightly upgrade timer (request $id)"
      if auto_upgrade_timer_write && systemctl daemon-reload && systemctl enable --now --quiet "$AUTO_UPGRADE_UNIT.timer"; then state=done; else state=failed; fi
    elif [ "$kind" = browser ]; then
      say "the home asked for the browser's system packages (request $id)"
      if browser_libraries; then state=done; else state=failed; fi
      failed="$BROWSER_PACKAGES_FAILED"
      missing="$(browser_missing_libraries "$chrome")"
      [ -z "$missing" ] || echo "install.sh: Chrome still lacks: $missing" >&2
    else
      say "the home asked to be set up for its desktop (request $id)"
      if desktop_host_setup "$group" "$prefix" "$group"; then state=done; else state=failed; fi
      failed="$DESKTOP_FAILED"
    fi
  else
    id="-"
    echo "install.sh: ignored a request that is not one this helper takes" >&2
  fi
  tmp="$(mktemp "$(dirname "$result")/.host-prep.XXXXXX")" || return 1
  printf 'id=%s\nstate=%s\nat=%s\nmissing=%s\nfailed=%s\n' "$id" "$state" "$(date +%s)" "$missing" "$failed" > "$tmp" || { rm -f "$tmp"; return 1; }
  chmod 640 "$tmp" && { chgrp "$group" "$tmp" 2>/dev/null || true; } && mv -f "$tmp" "$result"
}
# <<< browser-host

set_reach() {
  # Tailscale beside the account (and its relay) is not an install option: it is turned on and off on the installed
  # home, at any time (`cli tailscale on`, nebulium/reach/tailscale-cli.ts).
  case "$REACH_SET:$REACH:$1" in 1:tailscale:account|1:account:tailscale) die "--tailscale does not go with --claim: install with the app's command, then add Tailscale as one more way in (the relay stays): sudo /opt/$NAME/cli tailscale on" ;; esac
  [ "$REACH_SET" -eq 0 ] || die "choose one of --domain, --tailscale, --lan, --public-url, --local-only, --claim"; REACH_SET=1; REACH="$1"; REACH_ARG="${2:-}"
}

# The arguments as given, for running the whole of it again under the lock (install_locked).
ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --name) NAME="${2:?--name needs a value}"; shift 2 ;;
    --port) PORT="${2:?--port needs a value}"; shift 2 ;;
    --domain) set_reach domain "${2:?--domain needs a host name}"; shift 2 ;;
    --public-url) set_reach public-url "${2:?--public-url needs an address}"; shift 2 ;;
    --tailscale) set_reach tailscale; shift ;;
    --lan) set_reach lan; shift ;;
    --local-only) set_reach ""; shift ;;
    --claim) CLAIM="${2:?--claim needs the install code}"; set_reach account; shift 2 ;;
    --handoff) HANDOFF="${2:?--handoff needs the key}"; shift 2 ;;
    --account-url) ACCOUNT_URL="${2:?--account-url needs an address}"; shift 2 ;;
    --relay-only) RELAY_ONLY=1; shift ;;
    --no-browser) BROWSER=0; shift ;;
    --browser) BROWSER=1; shift ;;
    --no-desktop) DESKTOP=0; shift ;;
    --desktop) DESKTOP=1; shift ;;
    --bundle) BUNDLE="${2:?--bundle needs a file or an https address}"; shift 2 ;;
    --sha256) SHA256="${2:?--sha256 needs a value}"; shift 2 ;;
    --no-sandbox) SANDBOX=0; shift ;;
    --sandbox) SANDBOX=1; shift ;;
    --no-pair) PAIR=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --host-prep) HOST_PREP=1; shift ;;
    --recover) RECOVER=1; shift ;;
    --purge) PURGE=1; shift ;;
    -h|--help) sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

if [ -n "$CLAIM" ]; then
  # These go into a JSON file and a request body as they are, so they are exactly what the app makes, nothing else.
  [[ "$CLAIM" =~ ^nbi_[A-Za-z0-9_-]{43}$ ]] || { CLAIM=""; die "--claim takes the install code from the Nebulium app (nbi_…)"; }
  [ -z "$HANDOFF" ] || [[ "$HANDOFF" =~ ^[A-Za-z0-9_-]{43}$ ]] || die "--handoff takes the key from the Nebulium app"
  # https, or a service on this very machine (a check with a temporary account service): the home's credential is
  # never sent in the clear to another machine.
  [[ "$ACCOUNT_URL" =~ ^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?$ ]] || [[ "$ACCOUNT_URL" =~ ^http://127\.0\.0\.1:[0-9]{1,5}$ ]] \
    || die "--account-url takes an https address with no path"
else
  [ -z "$HANDOFF" ] || die "--handoff goes with --claim"
fi

[[ "$NAME" =~ ^[a-z][a-z0-9-]{1,24}$ ]] || die "--name must be lowercase letters, digits and dashes"
# One log per home (the default name's is /var/log/nebulium-install.log); --purge takes it away with the home.
LOG="/var/log/$NAME-install.log"
step prepare not_root
[ "$(id -u)" -eq 0 ] || { report prepare not_root; die "run it as root (sudo bash install.sh …)"; }
# (#277 round 9) One installation of a home at a time, from before anything of it is read to its very end (its state,
# the system's steps, the swap, the rollback, the units, the result): all of it run again under flock, which holds the
# lock itself (-o: nothing this run starts, a program left running included, keeps it). In /run, root's alone. Hers
# waits for one running; the nightly one does not: it is put off (busy) before anything is touched. Read from a pipe
# (round 10): the same lock, held by this shell. No flock here (util-linux): hers goes on as before, the nightly one is
# put off.
INSTALL_LOCK="/run/$NAME-install.lock"
SELF="${BASH_SOURCE[0]:-}"
LOCK_BUSY=0
install_locked() {
  [ -z "${NEB_INSTALL_LOCKED:-}" ] || return 0
  local code=0
  if ! command -v flock >/dev/null 2>&1; then [ "$NIGHTLY" -eq 0 ] || LOCK_BUSY=1; return 0; fi
  # (#277 round 10) Read from a pipe, nothing to run again: this very shell holds the lock to its end (what it starts
  # ends before it does: the home and the helpers are systemd's).
  if [ ! -f "$SELF" ]; then
    [ "$NIGHTLY" -eq 0 ] || { LOCK_BUSY=1; return 0; }
    exec 9>>"$INSTALL_LOCK"
    flock -n 9 || { echo "==> another installation of $NAME is running: this one waits for it to end"; flock 9; }
    return 0
  fi
  NEB_INSTALL_LOCKED=1 flock -n -E 75 -o "$INSTALL_LOCK" "$BASH" "$SELF" "$@" || code=$?
  if [ "$code" -eq 75 ]; then
    [ "$NIGHTLY" -eq 0 ] || { LOCK_BUSY=1; return 0; }
    echo "==> another installation of $NAME is running: this one waits for it to end"
    code=0
    NEB_INSTALL_LOCKED=1 flock -o "$INSTALL_LOCK" "$BASH" "$SELF" "$@" || code=$?
  fi
  exit "$code"
}
[ "$HOST_PREP" -eq 1 ] || [ "$RECOVER" -eq 1 ] || install_locked ${ARGS[@]+"${ARGS[@]}"}
# Everything from here on is kept in the log as well (a startup script has nobody watching its output).
touch "$LOG" && chmod 600 "$LOG" && exec > >(tee -a "$LOG") 2>&1
echo "==> $(date -u '+%Y-%m-%d %H:%M:%S UTC') install.sh $([ -n "$CLAIM" ] && echo '--claim …' || echo "$REACH")"
# Stopping with an error tells the account service the step and the problem (until finish below takes over).
trap '[ "$?" -eq 0 ] || report "$STEP" "$PROBLEM"' EXIT
step prepare unsupported_system
[ "$(uname -s)" = Linux ] || die "this installer is for Linux servers"
command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ] || die "this server does not run systemd"
command -v ss >/dev/null 2>&1 || die "the 'ss' command is needed to check ports (package iproute2)"
step prepare internal

PREFIX="/opt/$NAME"
DATA="/var/lib/$NAME"
HOLD_FILE="$DATA/data/nebulium/call-hold.json"
HOLD_ASK="$DATA/data/nebulium/call-hold-ask.json"
UNIT="$NAME-runtime.service"
UNIT_FILE="/etc/systemd/system/$UNIT"
ENV_DIR="/etc/$NAME"
# Written by this installer and only by it: what proves a user, folders and a unit of this name are a Nebulium home's.
MANIFEST="$ENV_DIR/nebulium-install.conf"
MANIFEST_MARK="# nebulium-install v1"
APPARMOR_FILE="/etc/apparmor.d/nebulium-bwrap-$NAME"
CHROME_APPARMOR_FILE="/etc/apparmor.d/nebulium-chrome-$NAME"
# The root helper for the browser's system packages (browser_libraries): the home writes HOST_PREP_REQUEST, the path
# unit starts the service, which runs this script's --host-prep and answers in the root-owned HOST_PREP_RESULT.
HOST_PREP_UNIT="$NAME-host-prep"
HOST_PREP_REQUEST="$DATA/host-prep/request"
HOST_PREP_RESULT="$ENV_DIR/host-prep.result"
DESKTOP_CHECK_FILE="$ENV_DIR/desktop-check"
remove_host_prep() {
  systemctl disable --now "$HOST_PREP_UNIT.path" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$HOST_PREP_UNIT.path" "/etc/systemd/system/$HOST_PREP_UNIT.service" "$HOST_PREP_RESULT" "$DESKTOP_CHECK_FILE"
}
# The root helper for commands the owner approves on her own device, one by one, to run as administrator
# (nebulium/hands/host/helper.ts): a service of its own, root with the home's group, its socket and key in
# /run/$NAME-host-admin (0750 root:$NAME), its audit log root's alone. Only with the sandbox on.
HOST_ADMIN_UNIT="$NAME-host-admin"
HOST_ADMIN_LOG="/var/log/$NAME-host-admin.log"
remove_host_admin() {
  systemctl disable --now "$HOST_ADMIN_UNIT.service" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$HOST_ADMIN_UNIT.service"
}
# The root helper behind the phone's Tailscale switch (nebulium/reach/tailscale-helper.ts): the home writes
# TAILSCALE_REQUEST (its own folder, one line "install|on|off <id>"), the path unit starts the service, which runs the
# bundled tailscale-cli.js apply as root and answers in the root-owned TAILSCALE_STATE the home's group may read.
TAILSCALE_UNIT="$NAME-tailscale"
TAILSCALE_REQUEST="$DATA/tailscale/request"
TAILSCALE_STATE="$ENV_DIR/tailscale.state"
tailscale_helper_write() { # port
  [[ "${1:-}" =~ ^[0-9]{4,5}$ ]] || return 1
  install -d -o "$NAME" -g "$NAME" -m 700 "$DATA/tailscale" || return 1
  cat > "/etc/systemd/system/$TAILSCALE_UNIT.path" <<TSPATH
[Unit]
Description=Nebulium home ($NAME): its request to install Tailscale or turn its Tailscale way in on or off

[Path]
PathChanged=$TAILSCALE_REQUEST
Unit=$TAILSCALE_UNIT.service

[Install]
WantedBy=multi-user.target
TSPATH
  cat > "/etc/systemd/system/$TAILSCALE_UNIT.service" <<TSSERVICE
[Unit]
Description=Nebulium home ($NAME): installs Tailscale, or turns its Tailscale way in on or off (install, on, off; nothing else)
After=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=30min
ExecStart=$PREFIX/node/bin/node $PREFIX/app/dist-server/tailscale-cli.js apply --request $TAILSCALE_REQUEST --state $TAILSCALE_STATE --port $1 --data-dir $DATA/data
TSSERVICE
  chmod 644 "/etc/systemd/system/$TAILSCALE_UNIT.path" "/etc/systemd/system/$TAILSCALE_UNIT.service" || return 1
  # What the home looks for to know the helper is there (reach/tailscale-switch.ts helperPlace); an answer is kept.
  if [ ! -f "$TAILSCALE_STATE" ] || [ -L "$TAILSCALE_STATE" ]; then rm -f "$TAILSCALE_STATE"; printf '{"id":null,"phase":"idle","at":0}\n' > "$TAILSCALE_STATE" || return 1; fi
  chown root:"$NAME" "$TAILSCALE_STATE" && chmod 640 "$TAILSCALE_STATE"
}
remove_tailscale_helper() {
  systemctl disable --now "$TAILSCALE_UNIT.path" >/dev/null 2>&1 || true
  systemctl stop "$TAILSCALE_UNIT.service" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$TAILSCALE_UNIT.path" "/etc/systemd/system/$TAILSCALE_UNIT.service" "$TAILSCALE_STATE"
}
# The nightly look for a new version (nebulium/phone/auto-upgrade.ts): the timer fires once a night at a moment picked
# anew each night between 03:00 and 05:00, server time (so that not every home asks at once), and its service only
# touches AUTO_UPGRADE_TICK as the home's user. The home decides the rest (on or off, every Agent idle, the version not
# failed twice) and upgrades through the administrator helper, as the phone's 升级 does. Nothing here runs as root.
AUTO_UPGRADE_UNIT="$NAME-auto-upgrade"
AUTO_UPGRADE_TICK="$DATA/data/nebulium/auto-upgrade.tick"
auto_upgrade_timer_write() {
  cat > "/etc/systemd/system/$AUTO_UPGRADE_UNIT.timer" <<AUTOTIMER
[Unit]
Description=Nebulium home ($NAME): once a night, between 03:00 and 05:00, its look for a new version

[Timer]
OnCalendar=*-*-* 03:00:00
RandomizedDelaySec=2h
AccuracySec=1min
Persistent=false
Unit=$AUTO_UPGRADE_UNIT.service

[Install]
WantedBy=timers.target
AUTOTIMER
  cat > "/etc/systemd/system/$AUTO_UPGRADE_UNIT.service" <<AUTOSERVICE
[Unit]
Description=Nebulium home ($NAME): tells the home it is time for its nightly look for a new version (a file touched, nothing else)

[Service]
Type=oneshot
User=$NAME
Group=$NAME
ExecStart=/usr/bin/env mkdir -p $DATA/data/nebulium
ExecStart=/usr/bin/env touch $AUTO_UPGRADE_TICK
AUTOSERVICE
  chmod 644 "/etc/systemd/system/$AUTO_UPGRADE_UNIT.timer" "/etc/systemd/system/$AUTO_UPGRADE_UNIT.service"
}
remove_auto_upgrade_timer() {
  systemctl disable --now "$AUTO_UPGRADE_UNIT.timer" >/dev/null 2>&1 || true
  rm -f "/etc/systemd/system/$AUTO_UPGRADE_UNIT.timer" "/etc/systemd/system/$AUTO_UPGRADE_UNIT.service"
}

ours() { [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] && [ "$(stat -c %u "$MANIFEST")" = 0 ] && [ "$(sed -n 1p "$MANIFEST")" = "$MANIFEST_MARK" ]; }
manifest_value() { sed -n "s/^$1=//p" "$MANIFEST" 2>/dev/null | head -n 1; }
# (#277 round 12, rule 4) The manifest written whole or not at all: a file of its own put in its place (stdin).
manifest_write() { cat > "$MANIFEST.tmp" && chmod 640 "$MANIFEST.tmp" && chown root:"$NAME" "$MANIFEST.tmp" && mv -f "$MANIFEST.tmp" "$MANIFEST"; }
# (#277 round 12, rule 4) A manifest cut short (written in place by a run killed as it wrote it, as installers did before
# round 12; a disk that filled): root's own file still, it is put back from the copy kept by that run's attempt (its run
# over, not ENDED), so the home is still found ours and what that run changed can be put back.
manifest_mended() {
  local one pid
  [ -f "$MANIFEST" ] && [ ! -L "$MANIFEST" ] && [ "$(stat -c %u "$MANIFEST")" = 0 ] || return 1
  for one in "$PREFIX"/.attempt.*; do
    [ -f "$one/manifest.prev" ] && [ -f "$one/state" ] && ! grep -qx "ENDED=1" "$one/state" || continue
    pid="$(cat "$one/pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
    [ "$(sed -n 1p "$one/manifest.prev")" = "$MANIFEST_MARK" ] || continue
    manifest_write < "$one/manifest.prev" || return 1
    echo "install.sh: the install settings were cut short by an upgrade cut off; put back from $one" >&2
    ours && return 0
    return 1
  done
  return 1
}

if [ "$HOST_PREP" -eq 1 ]; then
  ours || die "no Nebulium home named '$NAME' was installed by this installer"
  HOST_CHROME=""
  for candidate in "$PREFIX"/browser/chrome-*/chrome-*/chrome; do [ -x "$candidate" ] && HOST_CHROME="$candidate" && break; done
  host_prep_run "$HOST_PREP_REQUEST" "$HOST_PREP_RESULT" "$NAME" "$HOST_CHROME" "$PREFIX" "$(manifest_value DESKTOP)" || echo "install.sh: the helper could not write its answer" >&2
  exit 0
fi

if [ "$UNINSTALL" -eq 1 ]; then
  ours || die "no Nebulium home named '$NAME' was installed by this installer; nothing was removed"
  say "stopping $UNIT"
  systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
  rm -f "$UNIT_FILE"
  remove_host_prep
  remove_host_admin
  remove_tailscale_helper
  remove_auto_upgrade_timer
  remove_desktop_host "$NAME" "$PREFIX"
  systemctl daemon-reload
  # Tailscale's share to the home's port, if `cli tailscale on` made one: it would lead nowhere now.
  [ ! -x "$PREFIX/cli" ] || "$PREFIX/cli" tailscale off >/dev/null 2>&1 || true
  rm -rf "$PREFIX"
  # The browser in /opt/$NAME went with it, so its sandbox rule goes too.
  if [ -f "$CHROME_APPARMOR_FILE" ]; then apparmor_parser -R "$CHROME_APPARMOR_FILE" >/dev/null 2>&1 || true; rm -f "$CHROME_APPARMOR_FILE"; fi
  if [ "$PURGE" -eq 1 ]; then
    if [ -f "$APPARMOR_FILE" ]; then apparmor_parser -R "$APPARMOR_FILE" >/dev/null 2>&1 || true; rm -f "$APPARMOR_FILE"; fi
    rm -rf "$DATA" "$ENV_DIR"
    rm -f "/var/log/$NAME-install.log" "$HOST_ADMIN_LOG"
    # Folders the home left in /tmp (its MCP helpers' own): a user made later with the same id would own them.
    if id "$NAME" >/dev/null 2>&1; then find /tmp /var/tmp -maxdepth 1 -mindepth 1 -user "$NAME" -exec rm -rf {} + 2>/dev/null || true; userdel "$NAME" >/dev/null 2>&1 || true; fi
    say "removed $NAME, its data and its user"
  else
    say "removed the program; data is kept in $DATA (add --purge to delete it and the user)"
  fi
  exit 0
fi

# --- a name is ours, or free; never someone else's ---
EXISTING=0
if ours || manifest_mended; then
  EXISTING=1
else
  for taken in "$PREFIX" "$DATA" "$ENV_DIR" "$UNIT_FILE"; do
    [ ! -e "$taken" ] || die "$taken already exists and was not made by this installer; choose another --name"
  done
  ! id "$NAME" >/dev/null 2>&1 || die "a user named '$NAME' already exists on this server; choose another --name"
fi

# --- options: what was given now, else what this home was installed with, else the defaults ---
if [ "$EXISTING" -eq 1 ]; then
  [ -n "$PORT" ] || PORT="$(manifest_value PORT)"
  [ -n "$SANDBOX" ] || SANDBOX="$(manifest_value SANDBOX)"
  [ -n "$RELAY_ONLY" ] || RELAY_ONLY="$(manifest_value RELAY_ONLY)"
  [ -n "$BROWSER" ] || BROWSER="$(manifest_value BROWSER)"
  [ -n "$DESKTOP" ] || DESKTOP="$(manifest_value DESKTOP)"
  if [ "$REACH_SET" -eq 0 ]; then REACH="$(manifest_value REACH)"; REACH_ARG="$(manifest_value REACH_ARG)"; fi
fi
[ -n "$PORT" ] || PORT=8799
[ -n "$SANDBOX" ] || SANDBOX=1
[ -n "$BROWSER" ] || BROWSER=1
[ -n "$DESKTOP" ] || DESKTOP=1
[[ "$PORT" =~ ^[0-9]{1,5}$ ]] || die "--port must be a number"
PORT=$((10#$PORT))
[ "$PORT" -ge 1024 ] && [ "$PORT" -le 65534 ] || die "--port must be between 1024 and 65534"
WEBHOOK_PORT=$((PORT + 1))
[ "$SANDBOX" = 0 ] || [ "$SANDBOX" = 1 ] || die "the saved sandbox setting is damaged; pass --sandbox or --no-sandbox"
[ "$BROWSER" = 0 ] || [ "$BROWSER" = 1 ] || die "the saved browser setting is damaged; pass --browser or --no-browser"
[ "$DESKTOP" = 0 ] || [ "$DESKTOP" = 1 ] || die "the saved desktop setting is damaged; pass --desktop or --no-desktop"
# These two go into the unit's command line, so they are a bare host name and a bare https origin, nothing else.
HOST_RE='^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$'
case "$REACH" in
  domain) [[ "$REACH_ARG" =~ $HOST_RE ]] && [ "${#REACH_ARG}" -le 253 ] || die "--domain takes a host name such as home.example.com" ;;
  public-url)
    [[ "$REACH_ARG" =~ ^https://([^/:]+)(:[0-9]{1,5})?$ ]] && [[ "${BASH_REMATCH[1]}" =~ $HOST_RE ]] && [ "${#REACH_ARG}" -le 300 ] \
      || die "--public-url takes an https address with no path, such as https://home.example.com" ;;
  tailscale|lan|"") REACH_ARG="" ;;
  # The home's own name on 80 and 443 (direct), or the relay only; decided again below from the ports.
  account) REACH_ARG=direct ;;
  *) die "the saved way of reaching this home is damaged; pass --domain, --tailscale, --lan, --public-url or --local-only" ;;
esac

case "$(uname -m)" in
  x86_64|amd64) ARCH=x64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) step prepare unsupported_system; die "unsupported processor: $(uname -m)" ;;
esac

# The previous installer stays in place until the new home is healthy. In an unattended upgrade Bash is reading
# that very file: copying onto it would truncate the open file and Bash would continue reading at the old offset.
# A temporary file in the same directory lets rename replace the path without changing either open inode.
# (#358) So also when the two are one file (the same bundle, nothing downloaded): its owner and mode are put right.
put_installer() {
  local incoming="$1" destination="$2" staged
  staged="$(mktemp "${destination}.new.XXXXXX")" || return 1
  if ! install -o root -g root -m 755 "$incoming" "$staged" || ! mv -fT -- "$staged" "$destination"; then
    rm -f -- "$staged"
    return 1
  fi
}

# --- the bundle: beside this script, a file, or an address ---
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
WORK=""
POSTPONED=0
# (#277 round 8) This attempt's own folder. (round 9) The stop asked for, and seen; the rollback begun; the unit changed.
ATTEMPT=""
STOP_ASKED=0
STOPPED=0
ROLLING=0
UNIT_CHANGED=1
SWAPPED=0
ROLLED_BACK=0
# (#277 round 10) The unit written where systemd reads it (the very version run again: unit_put); how much a rollback put
# back (untouched: nothing was changed; all; partial, and what not: NOT_BACK), for the result to say it as it is.
UNIT_PUT=0
RESTORED=untouched
NOT_BACK=""
BUSY_SAID="another installation of this home is running, or it could not be stopped in time: not upgraded now; the nightly upgrade tries again shortly"
WAS_ACTIVE=0
# (#277 round 11) The home started by this run (the new version on trial, or the very version on its new unit); this
# run's end reached (committed, or its failure dealt with): both kept in the attempt's state (mark) for --recover.
STARTING=0
ENDED=0
# (#364) The very version put in place again (its files here were damaged) and seen answering: it stays, whatever comes
# after. What was there before is no better, and may not start.
KEPT=0

# (2026-12-11, Mind 2.0) The version before put back: Nebulium Mind's databases too, as they were before the upgrade.
# The new version's Mind may have opened them already and written them in a way the one put back cannot read (Mind 2.0's
# transcript.db: data version 3, which a Mind before it refuses), and the home would run without its memory and inner
# state. The new version copied them, before its Mind opened them, into mind-backups/<its Mind's version>-<time>/
# (nebulium/mind-client/data.ts prepareData); a copy made since this upgrade began ($2) is put back, and what was
# there is moved aside into mind-backups/rolled-back-<time>/, nothing deleted (mind-data.json too: the record of what was
# backed up for that version, so the next upgrade backs up again). No such copy: its Mind never opened them.
MIND_FILES="inner.db inner.db-wal inner.db-shm memory.db memory.db-wal memory.db-shm transcript.db transcript.db-wal transcript.db-shm"
MIND_FILES="$MIND_FILES mind-forget-pending.json mind-forget-agents-pending.json mind-retry.json mind-resend.json mind-outbox.json"
# What the home has told Mind once and for all (nebulium/mind-client): of the data put back it is told again.
MIND_TOLD="mind-history-told.json mind-gone-told.json mind-kept-told.json"
mind_data_back() {
  local neb="$1" began="$2" since made aside stage name files folders="" one
  [ -f "$began" ] && [ -d "$neb/mind-backups" ] || return 0
  # (#504) By the time in its name (UTC; the earliest since the upgrade began is the copy from before it), not by its
  # folder's: an old one something opened or took a file from since would pass for it.
  since="$(date -u -r "$began" +%Y%m%d-%H%M%S 2>/dev/null || date -u -r "$(stat -f %m "$began")" +%Y%m%d-%H%M%S)" || return 1
  made="$(find "$neb/mind-backups" -mindepth 1 -maxdepth 1 -type d -name '*-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]' ! -name 'rolled-back-*' ! -name '.*' 2>/dev/null \
    | awk -v since="$since" '{ at = substr($0, length($0) - 14); if (at >= since) print at, $0 }' | sort | head -n 1 | cut -d' ' -f2-)"
  [ -n "$made" ] || return 0
  files="$MIND_FILES"
  # What the copy was made of, the paths of what was not there too (data.ts COPIED_LIST); an earlier one has no such list.
  # A folder ends in "/": of it only what is missing is put back.
  if [ -s "$made/files.txt" ]; then
    files="$(grep -E '^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)?$' "$made/files.txt" | tr '\n' ' ')"
    folders="$(grep -E '^[A-Za-z0-9_-][A-Za-z0-9_.-]*/$' "$made/files.txt" | tr '\n' ' ')" || folders=""
  fi
  aside="$neb/mind-backups/rolled-back-$(date -u +%Y%m%d-%H%M%S)"
  stage="$neb/mind-backups/.putting-back"
  rm -rf "$stage" && mkdir -p "$stage" "$aside" || return 1
  for name in $files; do
    [ ! -e "$made/$name" ] || { mkdir -p "$(dirname "$stage/$name")" "$(dirname "$neb/$name")" && cp -p "$made/$name" "$stage/$name"; } || { rm -rf "$stage"; return 1; }
  done
  for name in $files $MIND_TOLD mind-data.json; do
    # (A key made since stays: nothing makes the same one again.)
    case "$name" in *.key) [ -e "$stage/$name" ] || continue ;; esac
    [ ! -e "$neb/$name" ] || { mkdir -p "$(dirname "$aside/$name")" && mv -f "$neb/$name" "$aside/$name"; } || return 1
  done
  for name in $files; do [ ! -e "$stage/$name" ] || mv -f "$stage/$name" "$neb/$name" || return 1; done
  for name in $folders; do
    for one in "$made/$name"*; do
      [ ! -f "$one" ] || [ -e "$neb/$name${one##*/}" ] || { mkdir -p "$neb/$name" && cp -p "$one" "$neb/$name"; } || return 1
    done
  done
  rm -rf "$stage"
  mv "$made" "$aside/" 2>/dev/null || true
  [ -z "${NAME:-}" ] || chown "$NAME:$NAME" "$aside" 2>/dev/null || true
  # (A folder that had to be made again here is the home's, not root's.)
  for name in $files $folders; do case "$name" in */*) [ -z "${NAME:-}" ] || [ ! -d "$neb/${name%/*}" ] || chown "$NAME:$NAME" "$neb/${name%/*}" || true ;; esac; done
  echo "install.sh: Nebulium Mind's data put back as it was before the upgrade; what the new version left is in $aside" >&2
}
# (#364) Instead of a rollback: the repaired program left as it is, running (started when it is down: the machine
# started again since, say), the damaged one's copy gone.
keep_repaired() {
  ! marked || rm -rf "$ATTEMPT/app.prev" "$ATTEMPT/node.prev"
  if { systemctl is-active --quiet "$UNIT" || systemctl start "$UNIT" >/dev/null 2>&1; } && home_ready; then
    ROLLED_BACK=1; RESTORED=all
    echo "    程序文件已修好，运行端正在运行；但安装的后续步骤没有完成，请再运行一次安装命令。" >&2
    echo "    The program's files are repaired and the runtime is running, but a later step of the installation did not finish: run the install command again." >&2
  else
    RESTORED=partial; NOT_BACK=start
    echo "install.sh: the program's files are repaired, but the home does not answer; see: journalctl -u $UNIT" >&2
  fi
}
rollback() {
  { [ "$SWAPPED" -eq 1 ] || [ "${UNIT_PUT:-0}" -eq 1 ]; } && [ "$ROLLING" -eq 0 ] || return 0
  ROLLING=1; [ "${KEPT:-0}" -eq 0 ] || { keep_repaired; return 0; }
  progress rollingBack
  local back=1 part
  # Stopped short of the stop, with nothing moved: the home runs on as it was; only a unit written for it goes back.
  if [ "$EXISTING" -eq 1 ] && [ "$STOP_ASKED" -eq 0 ] && [ ! -e "$ATTEMPT/app.prev" ] && [ ! -e "$ATTEMPT/node.prev" ]; then
    if [ "$UNIT_PUT" -eq 1 ] && [ -f "$ATTEMPT/unit.prev" ]; then
      { cp -f "$ATTEMPT/unit.prev" "$UNIT_FILE" && systemctl daemon-reload; } || { back=0; NOT_BACK="unit"; }
      # (#277 round 12, rule 4) All put back only once the home it left running is seen answering (home_ready).
      [ "$back" -eq 0 ] || [ "$WAS_ACTIVE" -eq 0 ] || home_ready || { back=0; NOT_BACK="start"; }
      RESTORED=all; [ "$back" -eq 1 ] || RESTORED=partial
    fi
    [ "$back" -eq 0 ] || ROLLED_BACK=1
    return 0
  fi
  if [ "$EXISTING" -eq 1 ]; then
    # (#277 round 11, Codex 2; round 12, rules 2 and 3) A home that runs (the new version on trial, the very version on
    # its new unit, one that did not stop) may have a call: stopped again only under the runtime's hold, waited for until
    # that call has ended, (round 15) ROLLBACK_WAIT_S at the most (hold_back). One failed or inactive is put back at once.
    hold_back
    echo "install.sh: putting the previous version back" >&2
    # (#277 round 9) Nothing put back under a home still running: the stop asked again, and seen (home_stopped). Not
    # seen: what is there stays, said as not put back.
    systemctl stop "$UNIT" >/dev/null 2>&1 || true
    if ! home_stopped; then
      for part in app node; do [ ! -e "$ATTEMPT/$part.prev" ] || NOT_BACK="$NOT_BACK $part"; done
      [ "$UNIT_PUT" -eq 0 ] || NOT_BACK="$NOT_BACK unit"
      if [ -n "$NOT_BACK" ]; then RESTORED=partial; echo "install.sh: the home did not stop, so the previous version was not put back (it is in $ATTEMPT); run: sudo bash $PREFIX/install.sh" >&2; else ROLLED_BACK=1; fi
      return 0
    fi
    # Each part moved aside (swap_in: its .prev in this attempt's folder), whatever came after: a halfway swap too. A step
    # that fails is said, the rest still done (finish runs this without set -e), and the result names it.
    for part in app node; do
      [ ! -e "$ATTEMPT/$part.prev" ] || { rm -rf "${PREFIX:?}/$part" && mv "$ATTEMPT/$part.prev" "$PREFIX/$part"; } || { back=0; NOT_BACK="$NOT_BACK $part"; echo "install.sh: $PREFIX/$part could not be put back; it is in $ATTEMPT/$part.prev" >&2; }
    done
    mind_data_back "$DATA/data/nebulium" "$ATTEMPT/began" || { back=0; NOT_BACK="$NOT_BACK mind"; echo "install.sh: Nebulium Mind's data could not be put back as it was before the upgrade; the copy is in $DATA/data/nebulium/mind-backups" >&2; }
    [ ! -f "$ATTEMPT/VERSION.prev" ] || cp -f "$ATTEMPT/VERSION.prev" "$PREFIX/VERSION" || { back=0; NOT_BACK="$NOT_BACK version"; }
    [ ! -f "$ATTEMPT/unit.prev" ] || cp -f "$ATTEMPT/unit.prev" "$UNIT_FILE" || { back=0; NOT_BACK="$NOT_BACK unit"; }
    [ ! -f "$ATTEMPT/manifest.prev" ] || cp -f "$ATTEMPT/manifest.prev" "$MANIFEST" || { back=0; NOT_BACK="$NOT_BACK settings"; }
    systemctl daemon-reload || true
    # (#277 round 11, Codex 3) Started again when it ran, or was starting, as the upgrade began, or is to run at boot;
    # all put back only once it is seen running and answering (home_ready).
    if [ "$WAS_ACTIVE" -eq 1 ] || systemctl is-enabled --quiet "$UNIT" 2>/dev/null; then
      if systemctl restart "$UNIT" >/dev/null 2>&1 && home_ready; then say "the previous version runs again"; else back=0; NOT_BACK="$NOT_BACK start"; echo "install.sh: the previous version did not start again; see: journalctl -u $UNIT" >&2; fi
    fi
    if [ "$back" -eq 1 ]; then ROLLED_BACK=1; RESTORED=all; else RESTORED=partial; fi
  elif [ "$EXISTING" -eq 0 ]; then
    echo "install.sh: removing the half-made installation" >&2
    systemctl disable --now "$UNIT" >/dev/null 2>&1 || true
    rm -f "$UNIT_FILE"; remove_host_prep; remove_host_admin; remove_tailscale_helper; remove_auto_upgrade_timer; remove_desktop_host "$NAME" "$PREFIX"; systemctl daemon-reload || true
    rm -rf "${PREFIX:?}"
    if [ -f "$CHROME_APPARMOR_FILE" ]; then apparmor_parser -R "$CHROME_APPARMOR_FILE" >/dev/null 2>&1 || true; rm -f "$CHROME_APPARMOR_FILE"; fi
    # Everything else this run made, so running the command again is a fresh installation and nothing half-made is
    # left running (the administrator helper) or kept (the claim file holds the install code and the key). The log
    # stays: it is what says why.
    if [ -f "$APPARMOR_FILE" ]; then apparmor_parser -R "$APPARMOR_FILE" >/dev/null 2>&1 || true; rm -f "$APPARMOR_FILE"; fi
    rm -rf "${DATA:?}" "${ENV_DIR:?}"
    rm -f "$HOST_ADMIN_LOG"
    # Folders the home left in /tmp (its MCP helpers' own): a user made later with the same id would own them.
    if id "$NAME" >/dev/null 2>&1; then find /tmp /var/tmp -maxdepth 1 -mindepth 1 -user "$NAME" -exec rm -rf {} + 2>/dev/null || true; userdel "$NAME" >/dev/null 2>&1 || true; fi
  fi
}
# (#277 round 10) Attempts' folders whose run has ended (its process gone; one with no word of its process yet, only
# once it is ten minutes old): never another run's still going. (round 12, rule 4) Never one cut off before its end (its
# state there, not ENDED): that is put back first (recover_attempts), not cleared.
attempts_clear() {
  local one pid
  for one in "$PREFIX"/.attempt.*; do
    [ -d "$one" ] || continue
    if [ -f "$one/state" ] && ! grep -qx "ENDED=1" "$one/state"; then continue; fi
    pid="$(cat "$one/pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]]; then ! kill -0 "$pid" 2>/dev/null || continue
    elif [ -n "$(find "$one" -maxdepth 0 -mmin -10 2>/dev/null)" ]; then continue; fi
    rm -rf "$one"
  done
}
# (#277 round 11, Codex 3; round 12, rule 4) Every attempt of this home cut off before its end (its state not ENDED, its
# process gone), the newest first: what it changed put back as a failed run's rollback does (the version before started
# again, a home that runs stopped only under the hold: rollback), its result written as that attempt's, its hold taken
# away. Run by whatever has the one lock first: the upgrade's unit as it ends (--recover), and every installation, hers
# too, as its first step. Each in a shell of its own (that attempt's state, not the installation's that runs it). Never a
# run still going, nor one that ended; nothing of a fresh installation (that is hers to run again).
recover_attempts() {
  local one pid id
  while IFS= read -r one; do
    [ -f "$one/state" ] && ! grep -qx "ENDED=1" "$one/state" || continue
    id="$(sed -n 's/^ATTEMPT_ID=\([0-9]\{1,16\}\)$/\1/p' "$one/state" | head -n 1)"
    [ -n "$id" ] || continue
    pid="$(cat "$one/pid" 2>/dev/null || true)"
    if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then continue; fi
    ( set +e; recover_attempt "$one" "$id" ) || true
  done < <(ls -1dt "$PREFIX"/.attempt.* 2>/dev/null || true)
}
recover_attempt() {
  local one="$1" key value
  NEB_UPGRADE_ATTEMPT="$2"
  EXISTING=0; WAS_ACTIVE=0; SAME=0; SWAPPED=0; STOP_ASKED=0; STOPPED=0; UNIT_PUT=0; STARTING=0; KEPT=0
  while IFS='=' read -r key value; do
    [[ "$value" =~ ^[0-9]{1,16}$ ]] || continue
    case "$key" in EXISTING|WAS_ACTIVE|SAME|SWAPPED|STOP_ASKED|STOPPED|UNIT_PUT|STARTING|KEPT) printf -v "$key" '%s' "$value" ;; esac
  done < "$one/state"
  [ "$EXISTING" -eq 1 ] || return 0
  ATTEMPT="$one"; ROLLING=0; ROLLED_BACK=0; RESTORED=untouched; NOT_BACK=""; STEP=interrupted; PROBLEM=interrupted; ENDED=0
  [ "$KEPT" -eq 1 ] || echo "install.sh: an upgrade of $NAME was cut off before its end; putting back what it changed" >&2
  rollback
  upgrade_result false
  release_hold
  ENDED=1; mark
  rm -f "$DATA/data/nebulium/upgrade-progress.json" 2>/dev/null
  [ -e "$one/app.prev" ] || [ -e "$one/node.prev" ] || rm -rf "$one"
}
# The new program into its place, part by part (#277 round 8): each part's old one moved into this attempt's folder
# first, which is what rollback goes by.
swap_in() {
  local part
  for part in app node; do
    [ ! -e "$PREFIX/$part" ] || mv "$PREFIX/$part" "$ATTEMPT/$part.prev"
    mv "$ATTEMPT/$part.new" "$PREFIX/$part"
  done
  # (#358) The very bundle here (bundle_here), its home gone down since: the program is its own copy, VERSION the same file.
  [ "$SRC/VERSION" -ef "$PREFIX/VERSION" ] || cp "$SRC/VERSION" "$PREFIX/VERSION"
}
# Ready means: this unit is running, and the program answering on the port is one of this unit's own processes. Within
# $1 seconds (a minute). The new version is given START_WAIT_S: a home used for long opens a large memory, or brings it
# to the new version's shape, for longer than a minute, and one still at it is not a failed one to be put back.
home_ready() {
  local waited=0 last="" now
  while :; do
    systemctl is-active --quiet "$UNIT" || return 1
    if port_free_or_ours "$PORT" && [ -n "$(ss -Hltn "sport = :$PORT" 2>/dev/null)" ] \
       && "$PREFIX/node/bin/node" -e "fetch('http://127.0.0.1:$PORT/api/health',{signal:AbortSignal.timeout(5000)}).then(async r=>process.exit(r.ok&&(await r.json()).app==='openmausbot'?0:1),()=>process.exit(1))" 2>/dev/null; then
      return 0
    fi
    # The time since the look before: ten seconds at most (a machine that stood still is not a home that failed), and
    # one where the clock cannot be read.
    if ! now="$(up_ms)"; then waited=$((waited + 1000)); now=""
    elif [ -n "$last" ]; then waited=$((waited + (now - last > 10000 ? 10000 : now - last))); fi
    last="$now"
    [ "$waited" -lt $((${1:-60} * 1000)) ] || return 1
    sleep 1
  done
}
# Whether port $1 is free, or held by this very home's own processes (its unit's group).
unit_pids() { systemctl show -p ControlGroup --value "$UNIT" 2>/dev/null | { read -r group; [ -n "$group" ] && cat "$CGROUP_ROOT$group/cgroup.procs" 2>/dev/null || true; }; }
port_free_or_ours() {
  local listeners pid mine
  listeners="$(ss -Hltnp "sport = :$1" 2>/dev/null || true)"
  [ -n "$listeners" ] || return 0
  mine="$(unit_pids)"
  for pid in $(grep -o 'pid=[0-9]*' <<<"$listeners" | cut -d= -f2 | sort -u); do
    grep -qx "$pid" <<<"$mine" || return 1
  done
  return 0
}
# How an upgrade of a home already here ended, for the home to tell the phone that asked for it
# (nebulium/phone/upgrade-outcome.ts): the version that runs now, and whether the previous one was put back.
upgrade_result() {
  [ "${EXISTING:-0}" -eq 1 ] && [ -d "$DATA/data/nebulium" ] || return 0
  local ok=$1 file="$DATA/data/nebulium/upgrade-result.json" running=false back=false version
  # "postponed" (#277 round 9): the nightly one put off with nothing changed (busy), tried again shortly. The attempt
  # the runtime named (NEB_UPGRADE_ATTEMPT, a number) is written back, for the runtime to match the result to it.
  if [ "$ok" = postponed ]; then ok=false; STEP=waiting; PROBLEM=busy; ROLLED_BACK=1; fi
  local attempt="" restored="" part parts="" tmp
  if [[ "${NEB_UPGRADE_ATTEMPT:-}" =~ ^[0-9]{1,16}$ ]]; then attempt=",\"attempt\":$NEB_UPGRADE_ATTEMPT"; fi
  # (#277 round 10) Its own file to write first (a nightly one put off beside another installation writes too).
  tmp="$file.${NEB_UPGRADE_ATTEMPT:-0}.$$.tmp"
  version="$(sed -n 1p "$PREFIX/VERSION" 2>/dev/null || true)"
  [ "$(systemctl is-active "$UNIT" 2>/dev/null || true)" = active ] && running=true
  [ "$ROLLED_BACK" -eq 1 ] && back=true
  # The step and the problem only when it failed: an upgrade that went well has neither (STEP and PROBLEM still hold
  # the last step's defaults then, which a reader would take for what went wrong).
  local failed=""
  [ "$ok" = true ] || failed="$(printf ',"step":"%s","problem":"%s"' "$STEP" "$PROBLEM")"
  # (#277 round 10) What a failure left, as seen here: nothing changed, all put back, or some of it not (and what).
  if [ "$ok" != true ]; then
    restored=",\"restored\":\"${RESTORED:-untouched}\""
    for part in ${NOT_BACK:-}; do parts="$parts${parts:+,}\"$part\""; done
    [ "${RESTORED:-untouched}" != partial ] || restored="$restored,\"notRestored\":[$parts]"
  fi
  printf '{"at":%s000%s,"ok":%s,"version":"%s"%s,"rolledBack":%s,"running":%s%s}\n' \
    "$(date +%s)" "$attempt" "$ok" "$version" "$failed" "$back" "$running" "$restored" > "$tmp" 2>/dev/null \
    && chown "$NAME:$NAME" "$tmp" 2>/dev/null && chmod 600 "$tmp" && mv -f "$tmp" "$file" || rm -f "$tmp"
}
# The home's log for its current run (since systemd last started it), where it says whether the sandbox came up; the
# last five minutes when systemd does not tell the run's id.
unit_log() {
  local id
  id="$(systemctl show -p InvocationID --value "$UNIT" 2>/dev/null || true)"
  if [ -n "$id" ]; then journalctl _SYSTEMD_INVOCATION_ID="$id" --no-pager 2>/dev/null || true
  else journalctl -u "$UNIT" --since "-5min" --no-pager 2>/dev/null || true; fi
}
# Whether the sandbox came up. Started now (RESTARTED=1): waited for up to a minute, its line can come a while after the
# home answers. Left running (the same version run again): its line is from when it started, maybe long ago; it is
# looked for once, and a log that no longer has it says nothing (the sandbox is not said to be down when it may be on).
# The log is read whole, then searched: a `| grep -q` under pipefail fails whenever grep stops reading before
# journalctl is done (SIGPIPE), even with the line there.
check_sandbox() {
  local box=0 tries=60 log
  [ "${RESTARTED:-1}" -eq 1 ] || tries=1
  for _ in $(seq 1 "$tries"); do
    log="$(unit_log)"
    case "$log" in *"bot box: on"*) box=1; break ;; *"bot box: off"*) box=2; break ;; esac
    [ "$tries" -eq 1 ] || sleep 1
  done
  if [ "$box" -eq 1 ]; then say "sandbox: on"
  elif [ "$box" -eq 2 ] || [ "${RESTARTED:-1}" -eq 1 ]; then echo "install.sh: WARNING: the sandbox did not come up; bots would run as the home's own user. See: journalctl -u $UNIT" >&2; fi
}
# Whether version $1 (X.Y.Z, the first line of a VERSION file) is older than $2; false when either is missing.
version_older() {
  [ -n "$1" ] && [ -n "$2" ] && [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]
}
# What is said at the end for a home linked to the account and run again without an install code: upgraded, put back
# to an older version than was here (WAS_VERSION, NEW_VERSION), or the very version already here left running (SAME=1);
# either way the phone is paired already. $1: how it is reached (direct or relay), $2: its address.
linked_again() {
  if [ "${SAME:-0}" -eq 1 ]; then
    if [ "$1" = direct ]; then echo "    这个版本已经装好并在运行，仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    This version is already installed and running; still linked to your account at $2. The app reconnects by itself; no need to pair again."
    else echo "    这个版本已经装好并在运行，仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    This version is already installed and running; still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
  elif [ "${PROGRAM_SEEN:-}" = damaged ]; then
    if [ "$1" = direct ]; then echo "    程序文件已修好，运行端已重新启动，仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    The program's files are repaired and the runtime restarted; still linked to your account at $2. The app reconnects by itself; no need to pair again."
    else echo "    程序文件已修好，运行端已重新启动，仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    The program's files are repaired and the runtime restarted; still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
  elif version_older "${NEW_VERSION:-}" "${WAS_VERSION:-}"; then
    if [ "$1" = direct ]; then echo "    已换回 $NEW_VERSION（原来是 $WAS_VERSION），仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    Went back to $NEW_VERSION (it was $WAS_VERSION); still linked to your account at $2. The app reconnects by itself; no need to pair again."
    else echo "    已换回 $NEW_VERSION（原来是 $WAS_VERSION），仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    Went back to $NEW_VERSION (it was $WAS_VERSION); still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
  elif [ "$1" = direct ]; then echo "    已升级，仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    Upgraded; still linked to your account at $2. The app reconnects by itself; no need to pair again."
  else echo "    已升级，仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    Upgraded; still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
}
# (#277 round 9) The home seen stopped: its unit not running, and none of its processes left (a minute at most). A stop
# asked for is not taken for one seen: nothing is moved or put back under a home still running. (round 10) Seen, not
# guessed: its state read as inactive or failed, and its processes read as none (no group, a group gone, or one read
# empty); a state or a group that cannot be read is not stopped.
CGROUP_ROOT=/sys/fs/cgroup
home_stopped() {
  local _ state group procs
  for _ in $(seq 1 "${STOP_WAIT:-60}"); do
    state="$(systemctl show -p ActiveState --value "$UNIT" 2>/dev/null)" || state=""
    if [ "$state" = inactive ] || [ "$state" = failed ]; then
      if group="$(systemctl show -p ControlGroup --value "$UNIT" 2>/dev/null)"; then
        if [ -z "$group" ] || [ ! -e "$CGROUP_ROOT$group" ]; then return 0; fi
        if procs="$(cat "$CGROUP_ROOT$group/cgroup.procs" 2>/dev/null)" && [ -z "$procs" ]; then return 0; fi
      fi
    fi
    sleep 1
  done
  return 1
}
# (#277 round 9, 6) The unit, written into this attempt's folder (unit.new), is put where systemd reads it only when it is
# to be used: the very version run again with its unit changed is restarted on it only with the hold in place (hold_ok),
# else put off with the unit as it was. UNIT_CHANGED: the home is to be started again on it. (round 10) UNIT_PUT: put
# there for the very version run again, so that a restart on it that fails, or is put off, puts the one before back.
unit_put() {
  UNIT_CHANGED=1
  [ ! -f "$ATTEMPT/unit.prev" ] || ! cmp -s "$ATTEMPT/unit.new" "$ATTEMPT/unit.prev" || UNIT_CHANGED=0
  [ "$SAME" -eq 0 ] || [ "$UNIT_CHANGED" -eq 0 ] || hold_get stop "$HOLD_MARGIN_S" || postpone_upgrade "$BUSY_SAID"
  [ "$SAME" -eq 0 ] || [ "$UNIT_CHANGED" -eq 0 ] || { UNIT_PUT=1; marked || { UNIT_PUT=0; die "this upgrade's state could not be written (the disk may be full): its unit is not put in place"; }; }
  cp "$ATTEMPT/unit.new" "$UNIT_FILE" && chmod 644 "$UNIT_FILE"
}
# The nightly upgrade put off (busy): this attempt's own folder goes, nothing of the home changed (a unit put in place
# for it goes back).
postpone_upgrade() {
  if [ "$UNIT_PUT" -eq 1 ] && [ -f "$ATTEMPT/unit.prev" ]; then cp -f "$ATTEMPT/unit.prev" "$UNIT_FILE" && systemctl daemon-reload; UNIT_PUT=0; fi
  [ -z "${ATTEMPT:-}" ] || rm -rf "$ATTEMPT"
  ATTEMPT=""
  SWAPPED=0
  POSTPONED=1
  say "$1"
  exit 0
}
# How far an upgrade of a home already here has got, for the phone's progress bar while it runs
# (nebulium/phone/upgrade-outcome.ts installerProgress): { stage, progress?, at } in a small file the home reads, taken
# away as the installer ends. Writing it never stops nor fails the upgrade.
progress() {
  [ "${EXISTING:-0}" -eq 1 ] && [ -d "$DATA/data/nebulium" ] || return 0
  local file="$DATA/data/nebulium/upgrade-progress.json"
  { printf '{"stage":"%s"%s,"at":%s000}\n' "$1" "${2:+,\"progress\":$2}" "$(date +%s)" > "$file.tmp" \
    && chown "$NAME:$NAME" "$file.tmp" && chmod 600 "$file.tmp" && mv -f "$file.tmp" "$file"; } 2>/dev/null || rm -f "$file.tmp" 2>/dev/null || true
}
# (#358) The hash of the bundle the installed program came from, kept beside it with that bundle's installer's hash and its
# VERSION: the release list naming that hash names a bundle of that very VERSION, so there is nothing to download to find
# that out. Read only while VERSION here is still that one (a version put back, or put in by hand, is not vouched for), the
# installer here is that one whole (running the command again is what puts a damaged one right), the home runs, and the
# program is there.
bundle_remember() { # never fails the installation
  local file="$PREFIX/bundle.sha256" installer
  # Nothing downloaded (bundle_here): what is kept stands.
  [ "$SRC" != "$PREFIX" ] || return 0
  rm -f "$file" 2>/dev/null || true
  [ -n "$BUNDLE_SHA256" ] || return 0
  installer="$(file_sha256 "$SRC/install.sh")"
  { { printf '%s\n' "$BUNDLE_SHA256" "$installer"; cat "$SRC/VERSION"; } > "$file.tmp" && chmod 644 "$file.tmp" && mv -f "$file.tmp" "$file"; } 2>/dev/null || rm -f "$file.tmp" 2>/dev/null || true
}
bundle_here() { # version hash
  local file="$PREFIX/bundle.sha256" installer
  [ "$EXISTING" -eq 1 ] && [ -f "$file" ] && [ ! -L "$file" ] && [ -f "$PREFIX/VERSION" ] || return 1
  [ "$(sed -n 1p "$file")" = "$2" ] && [ "$(sed -n 1p "$PREFIX/VERSION")" = "$1" ] && sed 1,2d "$file" | cmp -s - "$PREFIX/VERSION" || return 1
  installer="$(file_sha256 "$PREFIX/install.sh")"
  [ -n "$installer" ] && [ "$(sed -n 2p "$file")" = "$installer" ] || return 1
  [ -f "$PREFIX/app/cli.js" ] && [ -x "$PREFIX/node/bin/node" ] || return 1
  systemctl is-active --quiet "$UNIT" && program_whole
}
# (#361) Whether every file of app and node in $1 (a bundle unpacked, or the program here) is as the list that came with
# them says (app/FILES.sha256, bundle-files.mjs; its own hash is VERSION's line "files"). Others beside them do not count,
# and one of before there was a list is taken as it is.
files_right() {
  local listed
  listed="$(sed -n 's/^files \([0-9a-f]\{64\}\)$/\1/p' "$1/VERSION" 2>/dev/null | head -n 1)"
  [ -n "$listed" ] || return 0
  [ "$(file_sha256 "$1/app/FILES.sha256")" = "$listed" ] && (cd "$1" && sha256sum -c app/FILES.sha256) >/dev/null 2>&1
}
# (#361) Whether the program here is whole, looked at once a run. The nightly upgrade does not look: not a reason to start
# a home again at night.
PROGRAM_SEEN=""
program_whole() {
  if [ -z "${PROGRAM_SEEN:-}" ]; then
    PROGRAM_SEEN=whole
    if [ "$NIGHTLY" -eq 0 ] && ! files_right "$PREFIX"; then
      PROGRAM_SEEN=damaged
      echo "    这台服务器上的程序文件有缺失或损坏，将换上一份完好的，并重新启动运行端；数据不受影响。"
      echo "    Some of the program's files here are missing or damaged: a good copy replaces them and the runtime restarts; the data stays."
    fi
  fi
  [ "$PROGRAM_SEEN" = whole ]
}
file_sha256() { sha256sum "$1" 2>/dev/null | cut -d' ' -f1 || true; }
# Before an upgrade takes its place (the home stopped, the old program still there): the data folder, as it is, in one
# archive under $DATA/upgrade-snapshots (beside the data, never in it; --purge takes it with the rest), named by the
# version it was and when. What can be fetched again is left out: the desktop images and other tools, the local vector
# model, caches. So are Mind's own copies of its data from earlier upgrades: a copy of copies (a tester's home, 12-30:
# 4.2 GB of its 7.4, and the home stopped 3 minutes for it). Lightly compressed, for the home is stopped while it is made.
# The two newest are kept. Never stops the upgrade: with too little room, or a failure making it, the
# upgrade goes on and says so. A fresh installation has nothing to keep; the very version run again is not upgraded.
SNAPSHOT=""
SNAPSHOT_EXCLUDE="tools models cache nebulium/models nebulium/mind-backups"
snapshot_data() {
  [ "$EXISTING" -eq 1 ] && [ -d "$DATA/data" ] || return 0
  local dir="$DATA/upgrade-snapshots" from stamp file need=0 free part kept
  from="$(sed -n 1p "$PREFIX/VERSION" 2>/dev/null | tr -cd 'A-Za-z0-9._+-')"
  stamp="$(date -u +%Y%m%d-%H%M%S)"
  file="$dir/${from:-unknown}-$stamp.tar.gz"
  # Room: the folder's size without what is left out (as if nothing compressed), and a fifth more besides.
  need="$(du -sk "$DATA/data" 2>/dev/null | awk '{ print $1 }' || true)"; need=${need:-0}
  for part in $SNAPSHOT_EXCLUDE; do
    [ -d "$DATA/data/$part" ] || continue
    kept="$(du -sk "$DATA/data/$part" 2>/dev/null | awk '{ print $1 }' || true)"; need=$((need - ${kept:-0}))
  done
  mkdir -p "$dir" && chmod 700 "$dir" || { echo "    警告：没能建立升级前的数据备份目录 ${dir}，这次升级不做备份，照常进行。" ; echo "    Warning: could not make $dir; the upgrade goes on without a copy of the data from before it."; return 0; }
  free="$(df -Pk "$dir" 2>/dev/null | awk 'NR == 2 { print $4 }' || true)"
  if [ -n "$free" ] && [ "$free" -lt $((need + need / 5)) ]; then
    echo "    警告：磁盘空间不够（约需 $(( (need + need / 5) / 1024 )) MB，只剩 $((free / 1024)) MB），这次升级前没有备份数据，升级照常进行。腾出空间后，下次升级会照常备份。"
    echo "    Warning: not enough disk space (about $(( (need + need / 5) / 1024 )) MB needed, $((free / 1024)) MB free): no copy of the data was made before this upgrade; it goes on."
    return 0
  fi
  # Anchored: an Agent's own folder called data/cache, deeper down, is hers and is kept.
  set -- --anchored; for part in $SNAPSHOT_EXCLUDE; do set -- "$@" "--exclude=data/$part"; done
  if tar -C "$DATA" "$@" -cf - data 2>/dev/null | gzip -1 > "$file.part" 2>/dev/null && chmod 600 "$file.part" && mv -f "$file.part" "$file"; then
    SNAPSHOT="$file"
    # The two newest (this one among them); an interrupted one's leftovers go too.
    rm -f "$dir"/*.part
    kept=0
    for old in $(ls -1t "$dir"/*.tar.gz 2>/dev/null); do kept=$((kept + 1)); [ "$kept" -le 2 ] || rm -f "$old"; done
    echo "    升级前的数据已备份到 ${file}（$(du -h "$file" | awk '{ print $1 }')）；要恢复，依次运行："
    echo "    Data from before the upgrade is saved in $file; to restore it, run:"
    echo "      sudo systemctl stop $UNIT"
    echo "      sudo mv $DATA/data $DATA/data.before-restore"
    echo "      sudo tar -C $DATA -xzf $file"
    echo "      sudo mv $DATA/data.before-restore/tools $DATA/data.before-restore/models $DATA/data/ 2>/dev/null || true"
    echo "      sudo mv $DATA/data.before-restore/nebulium/models $DATA/data.before-restore/nebulium/mind-backups $DATA/data/nebulium/ 2>/dev/null || true"
    echo "      sudo systemctl start $UNIT"
  else
    rm -f "$file.part"
    echo "    警告：升级前的数据备份没有做成（磁盘可能满了），这次升级不做备份，照常进行。"
    echo "    Warning: the copy of the data from before the upgrade could not be made (the disk may be full); the upgrade goes on without it."
  fi
}
finish() {
  code=$?
  # (#277 round 9) Nothing in here ends it early: every step of the rollback, the result and the cleanup are done.
  set +e
  [ "$code" -eq 0 ] || { report "$STEP" "$PROBLEM"; rollback; }
  if [ "$UNINSTALL" -ne 1 ]; then if [ "$POSTPONED" -eq 1 ]; then upgrade_result postponed; elif [ "$code" -eq 0 ]; then upgrade_result true; else upgrade_result false; fi; fi
  [ -z "${DATA:-}" ] || rm -f "$DATA/data/nebulium/upgrade-progress.json" 2>/dev/null || true
  [ -z "$WORK" ] || rm -rf "$WORK"
  # (#277 round 8) This attempt's own folder, unless it keeps a part that could not be put back; (round 11) ended either
  # way (--recover leaves it).
  ENDED=1; mark
  [ -z "${ATTEMPT:-}" ] || [ -e "$ATTEMPT/app.prev" ] || [ -e "$ATTEMPT/node.prev" ] || rm -rf "$ATTEMPT"
  # (#277 round 10) Ended, the rollback done (the previous version seen answering, home_ready): calls taken again.
  release_hold
  exit "$code"
}
# (#277 round 11, Codex 3) Run by the upgrade's unit as it ends (ExecStopPost): its attempt, cut off before its end, put
# back and the home started (recover_attempts; round 12, rule 4: any attempt of the home cut off), under the one lock
# (waited for: the run it recovers is over).
if [ "$RECOVER" -eq 1 ]; then
  [ "$EXISTING" -eq 1 ] || exit 0
  if command -v flock >/dev/null 2>&1; then exec 9>>"$INSTALL_LOCK"; flock -w 900 9 || exit 0; fi
  recover_attempts
  exit 0
fi
# (#277 round 9) The nightly one put off before anything of the home is touched: another installation of it runs (or no
# flock here, install_locked). (round 11, Codex 2) The runtime's hold is asked for at the stop, not here (hold_get).
if [ "$LOCK_BUSY" -eq 1 ]; then POSTPONED=1; upgrade_result postponed; release_hold; say "$BUSY_SAID"; exit 0; fi
# (#277 round 12, rule 4) Recovery first: an attempt of this home cut off before its end (killed, its unit's --recover
# not run or not done) is put back before this installation does anything of its own.
[ "$EXISTING" -eq 0 ] || recover_attempts
trap finish EXIT

if [ "$REACH" = account ]; then
  report prepare
  step prepare disk_full
  # The program, Node and Caddy take some 400 MB; a little room besides.
  [ "$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }')" -ge 614400 ] 2>/dev/null || die "less than 600 MB free on this server"
  step download network
  # A machine just started may not have its network yet: wait for it (up to ten minutes), then go on.
  command -v curl >/dev/null 2>&1 || { step packages packages_failed; say "installing curl"; apt_install curl; step download network; }
  for i in $(seq 1 120); do
    if curl -sS -o /dev/null --connect-timeout 5 --max-time 10 "$ACCOUNT_URL/v1/capabilities" 2>/dev/null; then break; fi
    [ "$i" -lt 120 ] || die "this server could not reach the network"
    [ "$i" -ne 1 ] || say "waiting for the network"
    sleep 5
  done
  report download
fi
step download download_failed

# The installed copy (/opt/<name>/install.sh, which the home runs to upgrade itself from the phone) also sits beside
# app/ and node/: that is the installation, not a bundle, and copying it onto itself failed ("are the same file") and
# rolled every upgrade back. Run from there, it downloads the current release as the public command does.
PREFIX_REAL="$(cd "$PREFIX" 2>/dev/null && pwd -P || echo "$PREFIX")"
HERE_REAL="$(cd "$HERE" 2>/dev/null && pwd -P || echo "$HERE")"
# (#358) What the bundle was seen to hash to (bundle_remember); empty: not checked against any.
BUNDLE_SHA256=""
if [ -z "$BUNDLE" ] && [ -n "$HERE" ] && [ "$HERE_REAL" != "$PREFIX_REAL" ] && [ -f "$HERE/app/cli.js" ] && [ -x "$HERE/node/bin/node" ]; then
  SRC="$HERE"
else
  WORK="$(mktemp -d)"
  SRC=""
  if [ -z "$BUNDLE" ]; then
    # No bundle named: the current release. Which version it is and what each bundle hashes to comes from our site
    # (the list is three lines: "version X", "linux-x64 HASH", "linux-arm64 HASH"); the bundle itself from our
    # download host, and from GitHub when that cannot be reached. The hash is never taken from where the bundle is.
    command -v curl >/dev/null 2>&1 || die "curl is needed to download the bundle"
    # --sha256 with no bundle: as before, always downloaded.
    ASKED_SHA256="$SHA256"
    # An address that answers is not yet an address that has the thing (a site can answer every path with a page):
    # a list counts when it reads as one, a bundle when it hashes to what the list says. Otherwise the next source.
    read_list() {
      local list
      list="$(curl -fsL --retry 2 --connect-timeout 15 "$1" 2>/dev/null)" || return 1
      LATEST="$(awk '$1 == "version" { print $2 }' <<<"$list" | head -n 1)"
      SHA256="$(awk -v target="linux-$ARCH" '$1 == target { print $2 }' <<<"$list" | head -n 1)"
      [[ "$LATEST" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ "$SHA256" =~ ^[0-9a-f]{64}$ ]]
    }
    fetch_bundle() {
      download_with_progress "$1" "$WORK/bundle.tar.gz" -fL --retry 2 --connect-timeout 20 || return 1
      download_right "$1" "$WORK/bundle.tar.gz" -fL --retry 2 --connect-timeout 20
    }
    read_list "$RELEASE_LIST" || read_list "$RELEASE_LIST_FALLBACK" \
      || die "could not read the current release from $RELEASE_LIST or $RELEASE_LIST_FALLBACK; download a bundle yourself and pass --bundle FILE"
    FILE="nebulium-runtime-$LATEST-linux-$ARCH.tar.gz"
    # (#358) The very bundle this running home came from: nothing to download. The rest goes on as when the same bundle
    # is downloaded again (SAME below: the units are written again, and the home started again only if its own changed),
    # with the program here as its source.
    if [ -z "$ASKED_SHA256" ] && bundle_here "$LATEST" "$SHA256"; then
      SRC="$PREFIX"
      echo "    这台服务器上已经是当前版本 $LATEST，不用重新下载。"
      echo "    This server already has the current version $LATEST: nothing to download."
    else
      say "downloading Nebulium $LATEST"
      fetch_bundle "$DOWNLOAD_BASE/$LATEST/$FILE" \
        || { say "the main download address did not have it; trying GitHub"; fetch_bundle "$DOWNLOAD_FALLBACK/v$LATEST/$FILE"; } \
        || die "the bundle could not be downloaded, or is not the one the release list names; download it yourself and pass --bundle FILE"
    fi
  elif [[ "$BUNDLE" =~ ^https:// ]]; then
    command -v curl >/dev/null 2>&1 || die "curl is needed to download the bundle"
    say "downloading $BUNDLE"
    download_with_progress "$BUNDLE" "$WORK/bundle.tar.gz" -fL --retry 3 --connect-timeout 20
    if [ -z "$SHA256" ]; then
      # A checksum from beside the bundle catches a damaged download, not a replaced bundle; --sha256 does both.
      SHA256="$(curl -fsL --retry 3 --connect-timeout 20 "$BUNDLE.sha256" | awk '{print $1}' || true)"
      [ -n "$SHA256" ] || die "no checksum for the bundle: pass --sha256, or publish <bundle>.sha256 beside it"
    fi
    # Still wrong: said below, where every bundle is checked.
    download_right "$BUNDLE" "$WORK/bundle.tar.gz" -fL --retry 3 --connect-timeout 20 || true
  else
    [[ "$BUNDLE" != http://* ]] || die "the bundle address must be https"
    [ -f "$BUNDLE" ] || die "no such bundle file: $BUNDLE"
    cp "$BUNDLE" "$WORK/bundle.tar.gz"
  fi
  if [ -z "$SRC" ]; then
    if [ -n "$SHA256" ]; then
      progress verifying
      [[ "$SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || die "--sha256 takes 64 hex characters"
      echo "$SHA256  $WORK/bundle.tar.gz" | sha256sum -c - >/dev/null 2>&1 || die "the bundle's checksum does not match"
      BUNDLE_SHA256="$(tr 'A-F' 'a-f' <<<"$SHA256")"
    fi
    mkdir "$WORK/unpacked"
    # Nothing in the bundle may land outside its own folder, and nothing in it keeps an owner from the build machine.
    if tar -tzf "$WORK/bundle.tar.gz" | grep -Eq '(^|/)\.\.(/|$)|^/'; then die "that file is not a Nebulium bundle"; fi
    tar -xzf "$WORK/bundle.tar.gz" -C "$WORK/unpacked" --strip-components=1 --no-same-owner --no-same-permissions
    SRC="$WORK/unpacked"
    [ -f "$SRC/app/cli.js" ] && [ -x "$SRC/node/bin/node" ] || die "that file is not a Nebulium bundle"
  fi
fi
BUNDLE_TARGET="$(sed -n 3p "$SRC/VERSION" 2>/dev/null || true)"
[ "$BUNDLE_TARGET" = "linux-$ARCH" ] || die "this bundle is for ${BUNDLE_TARGET:-another platform}; this server needs linux-$ARCH"
# (#364) What is to go in place, before anything here is touched: one that lacks a file would only be found damaged the
# next time. (The program here as its own source: looked at above, bundle_here.)
if [ "$SRC" != "$PREFIX" ] && ! files_right "$SRC"; then
  echo "    这份安装包不完整或已损坏，没有安装；这台服务器上已有的程序没有改动。请重新下载安装包，再运行一次。" >&2
  echo "    This bundle is incomplete or damaged and was not installed; the program already on this server is unchanged. Download the bundle again and run this once more." >&2
  die "the bundle's files are not as its list says"
fi
"$SRC/node/bin/node" -e 'process.exit(0)' || die "the bundled Node does not run on this server (too old a system?)"

# --- ports: free, or held by this very home (port_free_or_ours, above) ---
for p in "$PORT" "$WEBHOOK_PORT"; do
  port_free_or_ours "$p" || die "port $p is already in use on this server; choose another with --port"
done
if [ "$REACH" = domain ]; then
  for p in 80 443; do
    port_free_or_ours "$p" || die "--domain needs ports 80 and 443, and $p is in use; use --public-url behind your own HTTPS proxy instead"
  done
fi
if [ "$REACH" = account ]; then
  # Another program on 80 or 443 is not ours to move: the home is then reached through the relay, and runs all the same.
  # --relay-only: ports 80 and 443 are not even looked at, and the home is never given the right to bind them.
  if [ "$RELAY_ONLY" = 1 ]; then
    REACH_ARG=relay
  else
    for p in 80 443; do
      port_free_or_ours "$p" || { [ "$REACH_ARG" = relay ] || say "port $p is in use by another program; this home will be reached through the relay"; REACH_ARG=relay; }
    done
  fi
fi

# --- the sandbox bots run in ---
step packages packages_failed
if [ "$SANDBOX" -eq 1 ] && ! { command -v bwrap >/dev/null 2>&1 && command -v socat >/dev/null 2>&1; }; then
  say "installing bubblewrap and socat"
  if command -v apt-get >/dev/null 2>&1; then
    apt_install bubblewrap socat
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q bubblewrap socat >/dev/null
  else
    die "install bubblewrap and socat with this system's package manager, then run this again (or pass --no-sandbox)"
  fi
fi

step start start_failed
# --- user and folders ---
if [ "$EXISTING" -eq 0 ]; then
  say "creating the system user $NAME"
  useradd --system --user-group --home-dir "$DATA/home" --no-create-home --shell /usr/sbin/nologin "$NAME"
  install -d -o root -g "$NAME" -m 750 "$ENV_DIR"
  printf '%s\n' "$MANIFEST_MARK" | manifest_write
fi
install -d -o root -g root -m 755 "$PREFIX"
install -d -o "$NAME" -g "$NAME" -m 700 "$DATA" "$DATA/data" "$DATA/home"
# Root's alone: systemd reads it as root before the home starts, and the root helpers read it as root. The Agents'
# sandbox sees /etc read-only as the home's user, so a group it shares could read what is put here (a Key, say).
[ -e "$ENV_DIR/runtime.env" ] || install -o root -g root -m 600 /dev/null "$ENV_DIR/runtime.env"
chown root:root "$ENV_DIR/runtime.env" && chmod 600 "$ENV_DIR/runtime.env"

# Some systems (Ubuntu 24.04 and later) stop an unprivileged program from making the namespaces bubblewrap needs
# unless an AppArmor profile allows it. Only when bubblewrap really fails for this user, and no profile for it exists
# under any name, a profile of our own name is added; another package's policy is never replaced.
if [ "$SANDBOX" -eq 1 ] && ! runuser -u "$NAME" -- bwrap --unshare-user --unshare-pid --ro-bind / / true >/dev/null 2>&1; then
  if [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = 1 ] && command -v apparmor_parser >/dev/null 2>&1 \
     && ! grep -rqsE '^[[:space:]]*profile[[:space:]]+[^ ]*[[:space:]]*/usr/bin/bwrap|^/usr/bin/bwrap' /etc/apparmor.d 2>/dev/null \
     && ! grep -qs 'bwrap' /sys/kernel/security/apparmor/profiles 2>/dev/null; then
    say "allowing bubblewrap to make its sandbox (AppArmor profile $APPARMOR_FILE)"
    cat > "$APPARMOR_FILE" <<PROFILE
abi <abi/4.0>,
include <tunables/global>

profile nebulium-bwrap-$NAME /usr/bin/bwrap flags=(unconfined) {
  userns,
}
PROFILE
    apparmor_parser -r "$APPARMOR_FILE" || { rm -f "$APPARMOR_FILE"; echo "install.sh: could not load the AppArmor profile" >&2; }
  fi
  runuser -u "$NAME" -- bwrap --unshare-user --unshare-pid --ro-bind / / true >/dev/null 2>&1 \
    || die "bubblewrap cannot make a sandbox for the user $NAME on this server (its security policy forbids it). Allow it, or install with --no-sandbox, where bots run as the home's own user."
fi

# --- the Agents' browser: what only root can give it. Never stops the installation: the home's own status of its
# browser says what is still missing, and running this again adds it. Each step checks itself (a function called
# with || runs without set -e).
if [ "$ARCH" = x64 ]; then read -r CHROME_PLATFORM CHROME_BYTES CHROME_SHA <<<"$CHROME_PIN_x64"; else read -r CHROME_PLATFORM CHROME_BYTES CHROME_SHA <<<"$CHROME_PIN_arm64"; fi
BROWSER_DIR="$PREFIX/browser"
CHROME_HOME="$BROWSER_DIR/chrome-$CHROME_VERSION-$CHROME_PLATFORM"
CHROME_BIN="$CHROME_HOME/chrome-$CHROME_PLATFORM/chrome"
fetch_chrome() {
  local zip="$1" file="$CHROME_VERSION/$CHROME_PLATFORM/chrome-$CHROME_PLATFORM.zip"
  fetch_pinned "$zip" "$CHROME_BYTES" "$CHROME_SHA" "$BROWSER_MIRROR/chrome-for-testing/$file" \
    "https://cdn.npmmirror.com/binaries/chrome-for-testing/$file" \
    "https://storage.googleapis.com/chrome-for-testing-public/$file"
}
browser_chrome() {
  if [ -x "$CHROME_BIN" ] && [ "$(cat "$CHROME_HOME/.sha256" 2>/dev/null)" = "$CHROME_SHA" ]; then return 0; fi
  command -v unzip >/dev/null 2>&1 || { echo "install.sh: unzip is missing, so Chrome cannot be unpacked" >&2; return 1; }
  install -d -o root -g root -m 755 "$BROWSER_DIR" || return 1
  # The download (about 190 MB) and Chrome unpacked (about 390 MB) side by side on the same disk.
  [ "$(df -Pk "$BROWSER_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')" -ge 819200 ] 2>/dev/null \
    || { echo "install.sh: less than 800 MB free; Chrome is left out (run this again with more room)" >&2; return 1; }
  local work
  work="$(mktemp -d "$BROWSER_DIR/.work.XXXXXX")" || return 1
  say "downloading Chrome for Testing $CHROME_VERSION for the Agents' browser (about 190 MB)"
  if ! fetch_chrome "$work/chrome.zip"; then rm -rf "$work"; echo "install.sh: Chrome could not be downloaded from any source" >&2; return 1; fi
  if ! unzip -q "$work/chrome.zip" -d "$work/unpacked" || [ ! -x "$work/unpacked/chrome-$CHROME_PLATFORM/chrome" ]; then rm -rf "$work"; return 1; fi
  rm -f "$work/chrome.zip"
  if ! { printf '%s\n' "$CHROME_SHA" > "$work/unpacked/.sha256" && chown -R root:root "$work/unpacked" && chmod -R go-w "$work/unpacked" \
         && chmod 755 "$work/unpacked" && rm -rf "$CHROME_HOME" && mv "$work/unpacked" "$CHROME_HOME"; }; then rm -rf "$work"; return 1; fi
  rm -rf "$work"
}
# Ubuntu 23.10 and later let an unprivileged program make the namespaces Chrome's sandbox needs only under an AppArmor
# rule: this one names exactly the root-owned Chrome above (as server/browser/chrome/host-setup.ts describes).
browser_sandbox_rule() {
  [ "$(sysctl -n kernel.apparmor_restrict_unprivileged_userns 2>/dev/null || echo 0)" = 1 ] || return 0
  command -v apparmor_parser >/dev/null 2>&1 || return 1
  printf '%s\n' "# Written by the Nebulium installer: lets its Chrome use its sandbox." "abi <abi/4.0>," "include <tunables/global>" "" \
    "profile nebulium-chrome-$NAME $CHROME_BIN flags=(unconfined) {" "  userns," "}" > "$CHROME_APPARMOR_FILE" || return 1
  apparmor_parser -r "$CHROME_APPARMOR_FILE" >/dev/null 2>&1 || { rm -f "$CHROME_APPARMOR_FILE"; return 1; }
}
CHROME_ENV=""
if [ "$BROWSER" -eq 1 ]; then
  say "preparing what the Agents' browser needs from this system"
  browser_libraries || echo "install.sh: WARNING: not all of the browser's system packages were installed${BROWSER_PACKAGES_FAILED:+ ($BROWSER_PACKAGES_FAILED)}; apt said why above, and the home can ask for them again" >&2
  if browser_chrome; then
    browser_sandbox_rule || echo "install.sh: WARNING: the browser's sandbox rule could not be loaded; the home's browser status will say so" >&2
    CHROME_ENV="Environment=OMB_CHROME_PATH=$CHROME_BIN"
    BROWSER_MISSING="$(browser_missing_libraries "$CHROME_BIN")"
    if [ -n "$BROWSER_MISSING" ]; then echo "install.sh: WARNING: Chrome still lacks these libraries: $BROWSER_MISSING" >&2; else say "Chrome has every library it needs"; fi
  else
    echo "install.sh: WARNING: Chrome was not put in place here; the home downloads one itself when it starts" >&2
  fi
else
  # --no-browser: nor does the home fetch one by itself (it still can from the app).
  CHROME_ENV="Environment=NEB_HANDS_AUTO=0"
fi
DESKTOP_ENV=""
DESKTOP_UNIT=""
if [ "$DESKTOP" -eq 1 ]; then
  say "preparing what an Agent's own desktop needs from this system"
  if ! desktop_host_setup "$NAME" "$PREFIX" "$NAME"; then
    echo "install.sh: WARNING: the desktop's setup is not complete here ($DESKTOP_FAILED); the home's status says so, and Prepare in the app asks again" >&2
    # Ubuntu 26.04: the desktop's containers do not start yet (runc cannot make its mount points there; being looked
    # into). Said plainly: everything else works.
    if [ "$(. /etc/os-release 2>/dev/null; echo "${ID:-}-${VERSION_ID:-}")" = ubuntu-26.04 ]; then
      echo "    Ubuntu 26.04 上 Agent 的独立桌面暂不可用（我们正在修）；聊天、浏览器、命令和其他功能都不受影响。"
      echo "    On Ubuntu 26.04 an Agent's own desktop is not available yet (being fixed); chat, the browser, commands and everything else work."
    fi
  fi
  RUN_UID="$(id -u "$NAME")"
  # Always written: the helper may finish later what is missing now, and the home then finds it with no new unit.
  DESKTOP_ENV="Environment=OMB_EXTRA_PATH=$PREFIX/podman/bin
Environment=NEB_DESKTOP_PODMAN=$PREFIX/podman/bin/podman
Environment=CONTAINERS_CONF=$PREFIX/podman/containers.conf
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$RUN_UID/bus
Environment=NEB_HOST_PREP_DESKTOP=1
Environment=NEB_DESKTOP_CHECK=$DESKTOP_CHECK_FILE"
  DESKTOP_UNIT="After=user@$RUN_UID.service
Wants=user@$RUN_UID.service"
else
  remove_desktop_host "$NAME" "$PREFIX"
  rm -rf "${PREFIX:?}/podman"
fi
if [ "$BROWSER" -eq 1 ] || [ "$DESKTOP" -eq 1 ]; then
  install -d -o "$NAME" -g "$NAME" -m 700 "$DATA/host-prep"
  CHROME_ENV="$CHROME_ENV
Environment=NEB_HOST_PREP_REQUEST=$HOST_PREP_REQUEST
Environment=NEB_HOST_PREP_RESULT=$HOST_PREP_RESULT"
fi

# --- stage the new program beside the old one before anything stops ---
# (#277 round 8) In this attempt's own folder, with what a failed start puts back: nothing another installation staged
# is taken away, nor anything of this one by another.
ATTEMPT="$(mktemp -d "$PREFIX/.attempt.XXXXXX")"
echo "$$" > "$ATTEMPT/pid"
mark
cp -R "$SRC/app" "$ATTEMPT/app.new"
cp -R "$SRC/node" "$ATTEMPT/node.new"
chown -R root:root "$ATTEMPT/app.new" "$ATTEMPT/node.new"
chmod -R go-w "$ATTEMPT/app.new" "$ATTEMPT/node.new"
# Nebulium Mind installed apart from the runtime (nebulium/mind-client/installed.ts): the home itself puts a newer Mind
# here, one folder per version, and changes to it; kept across upgrades of the runtime.
install -d -o "$NAME" -g "$NAME" -m 755 "$PREFIX/mind"

SERVE_ARGS="serve --port $PORT --data-dir $DATA/data --no-pair"
# Ports 80 and 443 are for Caddy alone (the home's name with its certificate): the program in the bundle is given the
# right to bind them (a file capability, below), never the home itself. A home process holding that right as an
# ambient capability makes bubblewrap refuse to start ("Unexpected capabilities but not setuid", 0.6 and older),
# and every Agent would then run unsandboxed as the home's own user.
LOW_PORTS=0
CAPS=""
case "$REACH" in
  domain) SERVE_ARGS="$SERVE_ARGS --domain $REACH_ARG"; LOW_PORTS=1 ;;
  public-url) SERVE_ARGS="$SERVE_ARGS --public-url $REACH_ARG" ;;
  tailscale) SERVE_ARGS="$SERVE_ARGS --tailscale" ;;
  lan) SERVE_ARGS="$SERVE_ARGS --lan" ;;
  # No address on the command line: the home gets its own name from the account service (nebulium/reach/).
  account) [ "$REACH_ARG" = relay ] || LOW_PORTS=1 ;;
esac

# --- swap: from here on a failure puts back what was there ---
# (#277 round 11, Codex 3) Starting (activating) counts as running: a rollback starts the version before again.
if systemctl is-active --quiet "$UNIT" || [ "$(systemctl show -p ActiveState --value "$UNIT" 2>/dev/null || true)" = activating ]; then WAS_ACTIVE=1; fi
# The very version that runs here (the same command run a second time, as a person does when pairing seems slow): the
# running home is left alone, so a phone pairing with it is not cut off. What is missing is still put in place, the
# unit is written again, and the home is started again only if its unit changed. A claim given again reaches the
# running home through its claim file (nebulium/reach: it looks every few seconds and hands the app a new pairing).
# (#361) A program here that is damaged is not the same: replaced, and the home started again, as an upgrade does.
SAME=0
WAS_VERSION=""; [ ! -f "$PREFIX/VERSION" ] || WAS_VERSION="$(sed -n 1p "$PREFIX/VERSION")"
NEW_VERSION="$(sed -n 1p "$SRC/VERSION")"
if [ "$EXISTING" -eq 1 ] && [ "$WAS_ACTIVE" -eq 1 ] && cmp -s "$SRC/VERSION" "$PREFIX/VERSION" && program_whole && [ -d "$PREFIX/app" ] && [ -d "$PREFIX/node" ]; then
  SAME=1
  rm -rf "$ATTEMPT/app.new" "$ATTEMPT/node.new"
fi
# What a failed start puts back.
if [ "$EXISTING" -eq 1 ]; then
  [ ! -f "$UNIT_FILE" ] || cp "$UNIT_FILE" "$ATTEMPT/unit.prev"
  cp "$MANIFEST" "$ATTEMPT/manifest.prev"
  [ ! -f "$PREFIX/VERSION" ] || cp "$PREFIX/VERSION" "$ATTEMPT/VERSION.prev"
fi
mark
# (#277 round 9, 10) The nightly one stops the home only with the runtime's hold in place; (round 11) asked for here, at
# the stop, after the download and the staging (hold_get); not given in time: put off (busy), nothing of the home changed.
[ "$SAME" -eq 1 ] || hold_get stop "$HOLD_MARGIN_S" || postpone_upgrade "$BUSY_SAID"
if [ "$SAME" -eq 1 ]; then
  say "Nebulium $(sed -n 1p "$PREFIX/VERSION") is already installed and running here: it is left running"
else
  SWAPPED=1
  # (2026-12-11) When this upgrade began, for putting Mind's data back if it is rolled back (mind_data_back).
  touch "$ATTEMPT/began"
  # (#277 round 9) Asked to stop, then seen stopped before anything is copied or moved (home_stopped); (round 10) also a
  # home not seen running (starting again by itself, say). The new version's start gets its time under the hold.
  if [ "$EXISTING" -eq 1 ]; then progress stopping; [ "$WAS_ACTIVE" -eq 0 ] || say "stopping the running home to upgrade it"; STOP_ASKED=1; marked || { STOP_ASKED=0; die "this upgrade's state could not be written (the disk may be full): the home is not stopped"; }; systemctl stop "$UNIT"; home_stopped || die "the running home did not stop"; STOPPED=1; mark; fi
  progress backingUp
  snapshot_data
  progress installing
  swap_in
fi
if [ "$BROWSER" -eq 1 ] || [ "$DESKTOP" -eq 1 ]; then
  cat > "/etc/systemd/system/$HOST_PREP_UNIT.path" <<PATHUNIT
[Unit]
Description=Nebulium home ($NAME): its request for the browser's system packages

[Path]
PathChanged=$HOST_PREP_REQUEST
Unit=$HOST_PREP_UNIT.service

[Install]
WantedBy=multi-user.target
PATHUNIT
  cat > "/etc/systemd/system/$HOST_PREP_UNIT.service" <<HELPERUNIT
[Unit]
Description=Nebulium home ($NAME): installs the browser's system packages, or sets up its desktop (fixed, nothing else)

[Service]
Type=oneshot
TimeoutStartSec=30min
ExecStart=/bin/bash $PREFIX/install.sh --host-prep --name $NAME
HELPERUNIT
  chmod 644 "/etc/systemd/system/$HOST_PREP_UNIT.path" "/etc/systemd/system/$HOST_PREP_UNIT.service"
else
  remove_host_prep
fi
HOST_ADMIN_ENV=""
if [ "$SANDBOX" -eq 1 ]; then
  cat > "/etc/systemd/system/$HOST_ADMIN_UNIT.service" <<ADMINUNIT
[Unit]
Description=Nebulium home ($NAME): runs, as administrator, each command its owner approved on her own device
After=network.target

[Service]
Type=simple
User=root
Group=$NAME
RuntimeDirectory=$HOST_ADMIN_UNIT
RuntimeDirectoryMode=0750
UMask=0027
ExecStart=$PREFIX/node/bin/node $PREFIX/app/dist-server/host-admin.js --name $NAME
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
ADMINUNIT
  chmod 644 "/etc/systemd/system/$HOST_ADMIN_UNIT.service"
  HOST_ADMIN_ENV="Environment=NEB_HOST_ADMIN_SOCKET=/run/$HOST_ADMIN_UNIT/admin.sock"
else
  remove_host_admin
fi
TAILSCALE_ENV=""
if tailscale_helper_write "$PORT"; then
  TAILSCALE_ENV="Environment=NEB_TAILSCALE_REQUEST=$TAILSCALE_REQUEST
Environment=NEB_TAILSCALE_STATE=$TAILSCALE_STATE"
else
  echo "install.sh: WARNING: the helper for switching Tailscale from the phone could not be written; it can still be turned on here: sudo $PREFIX/cli tailscale on" >&2
fi
AUTO_UPGRADE=0
if auto_upgrade_timer_write; then AUTO_UPGRADE=1; else echo "install.sh: WARNING: the nightly upgrade's timer could not be written; upgrade from the phone's runtime page instead" >&2; fi

# --- Caddy: the bundle's own copy (app/caddy/caddy, its digest checked when the bundle was built), so nothing is
# downloaded here; allowed to bind ports 80 and 443 by a file capability on that one root-owned file.
CADDY_BIN="$PREFIX/app/caddy/caddy"
CADDY_ENV=""
[ ! -x "$CADDY_BIN" ] || CADDY_ENV="Environment=OMB_CADDY_PATH=$CADDY_BIN"
if [ "$LOW_PORTS" -eq 1 ]; then
  caddy_may_bind() {
    [ -x "$CADDY_BIN" ] || return 1
    command -v setcap >/dev/null 2>&1 || { command -v apt-get >/dev/null 2>&1 && apt_install libcap2-bin; } || { command -v dnf >/dev/null 2>&1 && dnf install -y -q libcap >/dev/null; } || true
    command -v setcap >/dev/null 2>&1 && setcap cap_net_bind_service=+ep "$CADDY_BIN" 2>/dev/null \
      && getcap "$CADDY_BIN" 2>/dev/null | grep -q cap_net_bind_service
  }
  if caddy_may_bind; then
    say "Caddy may bind ports 80 and 443 (a file capability on $CADDY_BIN); the home itself may not"
  elif [ "$REACH" = account ]; then
    # Never the home: with that right bubblewrap would not start, and Agents would run unsandboxed.
    say "Caddy could not be given ports 80 and 443 here (no Caddy in this bundle, or no setcap); this home will be reached through the relay"
    REACH_ARG=relay
  else
    # --domain with a bundle that has no Caddy of its own (an older one): as before, the home holds the right, and
    # says that Agents may then run unsandboxed.
    echo "install.sh: WARNING: this bundle has no Caddy of its own; the home is given ports 80 and 443 itself, and on bubblewrap 0.6 and older the sandbox will not start. Install a newer bundle." >&2
    CAPS="AmbientCapabilities=CAP_NET_BIND_SERVICE"
  fi
fi
REACH_ENV=""
if [ "$REACH" = account ]; then
  [ "$REACH_ARG" = direct ] || REACH_ENV="Environment=NEB_REACH_DIRECT=0"
  [ "$ACCOUNT_URL" = https://account.nebulium.ai ] || REACH_ENV="$REACH_ENV
Environment=NEB_ACCOUNT_URL=$ACCOUNT_URL"
fi

manifest_write <<MANIFESTFILE
$MANIFEST_MARK
PORT=$PORT
REACH=$REACH
REACH_ARG=$REACH_ARG
SANDBOX=$SANDBOX
RELAY_ONLY=$RELAY_ONLY
BROWSER=$BROWSER
DESKTOP=$DESKTOP
MANIFESTFILE

say "writing $UNIT_FILE"
# (#286) When one process of the service is killed for memory (a browser goes first, server/oom-score.ts) the home goes on:
# systemd's default stops the whole service. No MemoryMax or MemoryHigh: the home's own guard (server/engine-memory.ts)
# watches the whole machine's memory, and a cap below it would have the kernel kill before the guard acts.
cat > "$ATTEMPT/unit.new" <<UNITFILE
[Unit]
Description=Nebulium home ($NAME, port $PORT)
After=network-online.target
Wants=network-online.target
$DESKTOP_UNIT

[Service]
Type=simple
User=$NAME
Group=$NAME
WorkingDirectory=$PREFIX/app
Environment=HOME=$DATA/home
Environment=PATH=$PREFIX/node/bin:/usr/local/bin:/usr/bin:/bin
Environment=OMB_BOT_BOX=$SANDBOX
Environment="OMB_CLI_PREFIX=sudo $PREFIX/cli"
Environment=OMB_DISABLE_MODEL_CATALOG_FETCH=1
Environment=OMB_COMPOSIO_BROKER=off
Environment=OMB_WEBHOOK_PORT=$WEBHOOK_PORT
Environment=NEB_MEMORY_GUARD=1
Environment=NEB_SERVER_HOME=1
$CADDY_ENV
$CHROME_ENV
$DESKTOP_ENV
$REACH_ENV
$HOST_ADMIN_ENV
$TAILSCALE_ENV
EnvironmentFile=-$ENV_DIR/runtime.env
ExecStart=$PREFIX/node/bin/node $PREFIX/app/cli.js $SERVE_ARGS
Restart=on-failure
RestartSec=5
OOMPolicy=continue
UMask=0077
$CAPS

[Install]
WantedBy=multi-user.target
UNITFILE
unit_put
if [ -n "$CLAIM" ]; then
  # The code and the key, for the home to claim with as it starts; it takes the file away once used.
  install -d -o "$NAME" -g "$NAME" -m 700 "$DATA/data/nebulium"
  CLAIM_FILE="$DATA/data/nebulium/reach-claim.json"
  ( umask 077; printf '{"code":"%s","handoffKey":"%s","accountUrl":"%s","direct":%s}\n' "$CLAIM" "$HANDOFF" "$ACCOUNT_URL" \
      "$([ "$REACH_ARG" = direct ] && echo true || echo false)" > "$CLAIM_FILE" )
  chown "$NAME:$NAME" "$CLAIM_FILE"
fi
step start start_failed
progress starting
# Said before the home starts: once it runs it reports its own steps (claim, address, …), which must come after this.
report start
systemctl daemon-reload
systemctl enable --quiet "$UNIT"
if [ "$BROWSER" -eq 1 ] || [ "$DESKTOP" -eq 1 ]; then systemctl enable --now --quiet "$HOST_PREP_UNIT.path" || echo "install.sh: WARNING: the helper for the browser's system packages did not start" >&2; fi
[ -z "$TAILSCALE_ENV" ] || systemctl enable --now --quiet "$TAILSCALE_UNIT.path" || echo "install.sh: WARNING: the helper for switching Tailscale from the phone did not start" >&2
[ "$AUTO_UPGRADE" -eq 0 ] || systemctl enable --now --quiet "$AUTO_UPGRADE_UNIT.timer" || echo "install.sh: WARNING: the nightly upgrade's timer did not start; upgrade from the phone's runtime page instead" >&2
if [ "$SANDBOX" -eq 1 ]; then
  systemctl enable --quiet "$HOST_ADMIN_UNIT.service" && systemctl restart "$HOST_ADMIN_UNIT.service" \
    || echo "install.sh: WARNING: the administrator helper did not start; Agents cannot run commands as administrator. See: journalctl -u $HOST_ADMIN_UNIT" >&2
fi
# (#277 round 10) The very version run again restarts the running home: once more only with the hold in place. (round
# 11, Codex 2) The start and its checks under the hold, renewed from now (hold_renew): not written, not started (the very
# version run again: put off; else the home is down, and the version before goes back). STARTING: what --recover and the
# rollback go by (a home this run started may have taken a call).
RESTARTED=0
if [ "$SAME" -eq 1 ] && [ "$UNIT_CHANGED" -eq 0 ]; then
  : # left running (above): nothing of it changed
else
  if [ "$SAME" -eq 1 ]; then hold_get stop "$HOLD_MARGIN_S" || postpone_upgrade "$BUSY_SAID"; STOP_ASKED=1; fi
  hold_renew || { [ "$SAME" -eq 0 ] || postpone_upgrade "$BUSY_SAID"; die "the runtime's hold on new calls could not be renewed"; }
  STARTING=1; marked || die "this upgrade's state could not be written (the disk may be full): the new version is not started"
  systemctl restart "$UNIT"
  RESTARTED=1
fi

say "waiting for the home to answer"
READY=0
! home_ready "$START_WAIT_S" || READY=1
if [ "$READY" -ne 1 ]; then
  echo "install.sh: the home did not start. Its last lines:" >&2
  journalctl -u "$UNIT" -n 30 --no-pager >&2 || true
  exit 1
fi
if [ "$EXISTING" -eq 1 ] && [ "$SAME" -eq 0 ] && cmp -s "$ATTEMPT/VERSION.prev" "$PREFIX/VERSION"; then
  # Not written down (the disk full): a run cut off after this is put back as any other, from a copy that must be whole.
  KEPT=1; ! marked || rm -rf "$ATTEMPT/app.prev" "$ATTEMPT/node.prev"
fi

if [ "$SANDBOX" -eq 1 ]; then
  # The server says in its log whether the sandbox came up (check_sandbox, above).
  check_sandbox
fi

# The home's own command line, as the home's own user; what the home prints as "run this" names it.
cat > "$PREFIX/cli" <<CLICMD
#!/bin/sh
case "\${1:-}" in
  pair) shift; exec runuser -u $NAME -- env HOME=$DATA/home OMB_CLI_PREFIX="sudo $PREFIX/cli" $PREFIX/node/bin/node $PREFIX/app/cli.js pair --port $PORT --data-dir $DATA/data "\$@" ;;
  status|devices) command=\$1; shift; exec runuser -u $NAME -- env HOME=$DATA/home OMB_CLI_PREFIX="sudo $PREFIX/cli" $PREFIX/node/bin/node $PREFIX/app/cli.js "\$command" "\$@" --port $PORT --data-dir $DATA/data ;;
  doctor) shift; exec runuser -u $NAME -- env HOME=$DATA/home OMB_CLI_PREFIX="sudo $PREFIX/cli" $PREFIX/node/bin/node $PREFIX/app/cli.js doctor --host "\$@" --port $PORT --data-dir $DATA/data ;;
  logs) shift; if [ "\${1:-}" = phone ]; then shift; exec runuser -u $NAME -- env HOME=$DATA/home $PREFIX/node/bin/node $PREFIX/app/dist-server/client-diagnostics-cli.js --data-dir $DATA/data "\$@"; fi; if [ "\${1:-}" = crash ]; then shift; exec runuser -u $NAME -- env HOME=$DATA/home $PREFIX/node/bin/node $PREFIX/app/dist-server/crash-reports-cli.js --data-dir $DATA/data "\$@"; fi; exec journalctl -u $UNIT --no-pager -n "\${1:-200}" ;;
  tailscale) shift; exec env OMB_CLI_PREFIX="sudo $PREFIX/cli" $PREFIX/node/bin/node $PREFIX/app/dist-server/tailscale-cli.js "\$@" --port $PORT --data-dir $DATA/data ;;
  *) echo "usage: sudo $PREFIX/cli pair [--phone] [--label NAME] [--ttl 24h] | status | devices [revoke ID] | doctor | tailscale on|off|status | logs [LINES] | logs phone [--device ID] [--since TIME] [--until TIME] [--local] [--help] | logs crash [list | export ID] [--help]" >&2; exit 2 ;;
esac
CLICMD
cat > "$PREFIX/pair" <<PAIRCMD
#!/bin/sh
# Prints a new pairing code for the Nebulium app.
exec $PREFIX/cli pair "\$@"
PAIRCMD
chmod 755 "$PREFIX/cli" "$PREFIX/pair"
put_installer "$SRC/install.sh" "$PREFIX/install.sh"
bundle_remember
# The new version runs: the installation stands, and the copy kept for a failed start is no longer needed.
SWAPPED=0
UNIT_PUT=0
ENDED=1; mark
rm -rf "$ATTEMPT"
ATTEMPT=""
# (#277 round 10) Committed: calls taken again (the new version reads the file gone).
release_hold
# What an older installer left by these names, and an attempt whose run has ended without its folder going (killed).
rm -rf "$PREFIX/app.new" "$PREFIX/node.new" "$PREFIX/app.prev" "$PREFIX/node.prev" "$PREFIX/VERSION.prev" "$PREFIX/unit.prev" "$PREFIX/manifest.prev" "$PREFIX/upgrade-began.prev"
attempts_clear
# Likewise a Chrome of an earlier pin, and what an interrupted download left; kept until now for a version put back.
if [ "$BROWSER" -eq 1 ] && [ -x "$CHROME_BIN" ]; then
  for old in "$BROWSER_DIR"/chrome-* "$BROWSER_DIR"/.work.*; do [ ! -e "$old" ] || [ "$old" = "$CHROME_HOME" ] || rm -rf "$old"; done
fi

say "Nebulium $(sed -n 1p "$PREFIX/VERSION") is running as $UNIT (data: $DATA/data)"
STEP=claim
if [ "$REACH" = account ]; then
  # The home links itself, gets its name and certificate, and hands the app its pairing; up to eight minutes are
  # waited here to say how that went. It goes on by itself afterwards either way.
  STATE="$DATA/data/nebulium/reach.json"
  read_reach() { [ -f "$STATE" ] && "$PREFIX/node/bin/node" -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write([s.step||"-",s.via||"-",(s.problem&&s.problem.code)||"-",s.address||"-",s.handoff?"waiting":"-"].join(" "))' "$STATE" 2>/dev/null; }
  say "linking this home to your Nebulium account"
  LAST=""
  for _ in $(seq 1 96); do
    NOW="$(read_reach || true)"
    [ "$NOW" = "$LAST" ] || { [ -z "$NOW" ] || echo "    $NOW"; LAST="$NOW"; }
    read -r R_STEP R_VIA R_PROBLEM R_ADDRESS R_HANDOFF <<<"${NOW:-- - - - -}"
    case "$R_PROBLEM" in code_invalid|home_limit) break ;; esac
    if [ "$R_VIA" != - ] && { [ "$R_STEP" = handoff ] || [ "$R_STEP" = done ] || [ -z "$HANDOFF" ]; }; then break; fi
    sleep 5
  done
  case "$R_PROBLEM" in
    code_invalid) echo "    安装码无效或已过期。请在 Nebulium App 中重新生成安装命令，再运行一次。" ; echo "    The install code is invalid or has expired. Create a new install command in the Nebulium app and run it again." ;;
    home_limit) echo "    该账号下的运行端数量已达上限。请先在 App 中移除不再使用的运行端，再运行一次。" ; echo "    This account has the most runtimes it can hold. Remove one in the app, then run this again." ;;
    *)
      # An upgrade (no --claim): her phone is paired already; nothing to finish in the app.
      if [ -z "$CLAIM" ] && [ "$EXISTING" -eq 1 ]; then
        linked_again "$R_VIA" "$R_ADDRESS"
      elif [ "$R_VIA" = direct ]; then echo "    已挂到你的账号，网址 $R_ADDRESS。回到 Nebulium App 即可完成配对。"; echo "    Linked to your account at $R_ADDRESS. Open the Nebulium app to finish pairing."
      elif [ "$R_VIA" = relay ]; then echo "    已挂到你的账号，经中继连接。回到 Nebulium App 即可完成配对。"; echo "    Linked to your account, reached through the relay. Open the Nebulium app to finish pairing."
      else echo "    运行端已启动，正在后台挂到你的账号，完成后 App 会显示。"; echo "    The runtime is running and still linking itself to your account; the app shows it once done."; fi ;;
  esac
fi
case "$REACH" in
  "") echo "    It answers only on this machine (127.0.0.1:$PORT). Run this again with --domain, --tailscale, --lan or --public-url so a phone can reach it." ;;
  domain)
    # Whether the name leads here yet, said in words (a beta user was left with a name that did not: no word of why, and
    # no other way in). Asked for up to 90 s: the certificate takes a moment after the name points here.
    say "checking https://$REACH_ARG from outside"
    DOMAIN_STATE="$("$PREFIX/node/bin/node" -e '
      const [name, port] = process.argv.slice(1);
      const dns = require("node:dns").promises;
      const wellKnown = "/.well-known/openmausbot/environment";
      (async () => {
        let ips = [];
        try { ips = await dns.resolve4(name); } catch (error) { if (["ENOTFOUND", "ENODATA"].includes(error.code)) return "nodns"; }
        const local = await (await fetch(`http://127.0.0.1:${port}${wellKnown}`)).json().catch(() => ({}));
        let last = "noanswer";
        for (const end = Date.now() + 90_000; Date.now() < end;) {
          try {
            const remote = await (await fetch(`https://${name}${wellKnown}`, { signal: AbortSignal.timeout(8_000), redirect: "error" })).json().catch(() => null);
            if (remote && remote.environmentId === local.environmentId) return "ok";
            if (remote && remote.environmentId) return "other " + ips.join(",");
            last = "noanswer " + ips.join(",");
          } catch (error) {
            const code = error.cause && error.cause.code || "";
            last = (/CERT|SSL|TLS|ERR_TLS/i.test(code + " " + error.message) ? "nocert " : "noanswer ") + ips.join(",");
          }
          await new Promise((resolve) => setTimeout(resolve, 5_000));
        }
        return last;
      })().then((state) => process.stdout.write(state), () => process.stdout.write("unknown"));
    ' "$REACH_ARG" "$PORT" 2>/dev/null || echo unknown)"
    read -r D_STATE D_IPS <<<"$DOMAIN_STATE"
    case "$D_STATE" in
      ok) echo "    网址 https://$REACH_ARG 已可用，手机和浏览器都能打开。"; echo "    https://$REACH_ARG answers as this home." ;;
      nodns) echo "    $REACH_ARG 还没有解析记录：请在域名服务商处加一条 A 记录指向这台服务器的公网 IP；生效后证书会自动申请，不用再运行安装命令。"
             echo "    $REACH_ARG has no DNS record yet: add an A record pointing at this server's public IP; the certificate follows by itself." ;;
      other) echo "    $REACH_ARG 指向的是另一台服务器（${D_IPS}）：请把 A 记录改成这台服务器的公网 IP。"
             echo "    $REACH_ARG points at another server (${D_IPS}): point its A record at this server." ;;
      nocert) echo "    $REACH_ARG 已指向这里，证书还在申请中（通常一两分钟）。稍后用浏览器打开 https://$REACH_ARG 看看；一直打不开请看：sudo $PREFIX/cli logs"
              echo "    $REACH_ARG points here; its certificate is still being fetched (a minute or two). Try https://$REACH_ARG later; if it never opens: sudo $PREFIX/cli logs" ;;
      *) echo "    从外面还连不上 https://$REACH_ARG（解析到 ${D_IPS:-未知}）。请检查：① A 记录是否指向这台服务器的公网 IP；② 云服务商的安全组/防火墙是否放行了 TCP 80 和 443。在中国大陆，没有备案的域名在 80/443 上会被拦截。"
         echo "    https://$REACH_ARG cannot be reached from outside yet (it resolves to ${D_IPS:-nothing}). Check that its A record points at this server and that the provider's firewall allows TCP 80 and 443." ;;
    esac
    if [ "$D_STATE" != ok ]; then
      echo "    运行端已经在运行，网址修好后会自己生效。不想等网址的话：用 Nebulium App 里“添加运行端”给出的安装命令（带安装码）在这台服务器上再运行一次，运行端会挂到你的账号、经中继连接，不需要网址，也不用开放任何端口；数据保留。"
      echo "    The runtime is running and takes the name by itself once it works. Not to wait for it: run the install command the Nebulium app gives (with an install code) on this server; the runtime is then linked to your account and reached through the relay, with no name and no open port; the data stays."
    fi ;;
esac
# The account mode needs no pairing code: the app gets its pairing through the handoff (and a code would land in a
# startup script's log).
if [ "$PAIR" -eq 1 ] && [ -n "$REACH" ] && [ "$REACH" != account ]; then
  say "pairing code for the Nebulium app (make another later with: sudo $PREFIX/pair)"
  "$PREFIX/pair" || echo "install.sh: could not make a pairing code now; try: sudo $PREFIX/pair" >&2
fi
