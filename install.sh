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
# Chrome's system libraries and fonts with apt and puts a root-owned Chrome for Testing in /opt/<name>/browser (pinned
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

# >>> browser-host (nebulium/hands/install-browser.test.ts runs this block alone, with a stand-in apt)
# The system packages the Agents' browser needs (nebulium/hands/host-packages.ts BROWSER_HOST_PACKAGES, the test keeps
# the two the same): Chrome's libraries and fonts, and unzip. Each entry is the names to try in order (Ubuntu 24.04 and
# Debian 13 renamed some with t64). It is also all that --host-prep ever installs.
BROWSER_PACKAGES=(
  "libnss3" "libglib2.0-0t64 libglib2.0-0" "libatk1.0-0t64 libatk1.0-0" "libatk-bridge2.0-0t64 libatk-bridge2.0-0"
  "libatspi2.0-0t64 libatspi2.0-0" "libdbus-1-3" "libx11-6" "libxcb1" "libxcomposite1" "libxdamage1" "libxext6"
  "libxfixes3" "libxrandr2" "libxkbcommon0" "libgbm1" "libasound2t64 libasound2" "libexpat1"
  "fonts-liberation" "fonts-noto-color-emoji" "fonts-noto-cjk" "libcups2t64 libcups2" "libcairo2" "libpango-1.0-0" "unzip"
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
    [ -z "$unknown" ]
    return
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
  local prefix="$1" asset bytes sha arch work url home="$1/podman"
  case "$(uname -m)" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) return 1 ;; esac
  if [ "$arch" = x64 ]; then read -r asset bytes sha <<<"$DESKTOP_PODMAN_x64"; else read -r asset bytes sha <<<"$DESKTOP_PODMAN_arm64"; fi
  if [ "$(cat "$home/.sha256" 2>/dev/null)" != "$sha" ] || [ ! -x "$home/usr/local/bin/podman" ]; then
    work="$(mktemp -d "$prefix/.podman.XXXXXX")" || return 1
    for url in "$DESKTOP_MIRROR/desktop/podman/$DESKTOP_PODMAN_VERSION/$asset" \
               "https://github.com/mgoltzsche/podman-static/releases/download/v$DESKTOP_PODMAN_VERSION/$asset"; do
      rm -f "$work/podman.tar.gz"
      curl -fsSL --retry 2 --connect-timeout 20 --speed-limit 51200 --speed-time 60 -o "$work/podman.tar.gz" "$url" 2>/dev/null || continue
      [ "$(wc -c < "$work/podman.tar.gz" | tr -d ' ')" = "$bytes" ] || continue
      echo "$sha  $work/podman.tar.gz" | sha256sum -c - >/dev/null 2>&1 && break
      rm -f "$work/podman.tar.gz"
    done
    [ -f "$work/podman.tar.gz" ] || { rm -rf "$work"; echo "install.sh: podman could not be downloaded from any source" >&2; return 1; }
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
if ours; then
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

# --- the bundle: beside this script, a file, or an address ---
HERE="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || true)"
WORK=""
SWAPPED=0
ROLLED_BACK=0
WAS_ACTIVE=0

rollback() {
  [ "$SWAPPED" -eq 1 ] && [ "$ROLLED_BACK" -eq 0 ] || return 0
  ROLLED_BACK=1
  progress rollingBack
  if [ "$EXISTING" -eq 1 ] && [ -d "$PREFIX/app.prev" ] && [ -d "$PREFIX/node.prev" ]; then
    echo "install.sh: putting the previous version back" >&2
    systemctl stop "$UNIT" >/dev/null 2>&1 || true
    for part in app node; do rm -rf "${PREFIX:?}/$part"; mv "$PREFIX/$part.prev" "$PREFIX/$part"; done
    [ ! -f "$PREFIX/VERSION.prev" ] || mv -f "$PREFIX/VERSION.prev" "$PREFIX/VERSION"
    [ ! -f "$PREFIX/unit.prev" ] || cp -f "$PREFIX/unit.prev" "$UNIT_FILE"
    [ ! -f "$PREFIX/manifest.prev" ] || cp -f "$PREFIX/manifest.prev" "$MANIFEST"
    rm -f "$PREFIX/unit.prev" "$PREFIX/manifest.prev"
    systemctl daemon-reload || true
    if [ "$WAS_ACTIVE" -eq 1 ]; then systemctl restart "$UNIT" >/dev/null 2>&1 || echo "install.sh: the previous version did not restart; see: journalctl -u $UNIT" >&2; fi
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
# How an upgrade of a home already here ended, for the home to tell the phone that asked for it
# (nebulium/phone/upgrade-outcome.ts): the version that runs now, and whether the previous one was put back.
upgrade_result() {
  [ "${EXISTING:-0}" -eq 1 ] && [ -d "$DATA/data/nebulium" ] || return 0
  local ok=$1 file="$DATA/data/nebulium/upgrade-result.json" running=false back=false version
  version="$(sed -n 1p "$PREFIX/VERSION" 2>/dev/null || true)"
  [ "$(systemctl is-active "$UNIT" 2>/dev/null || true)" = active ] && running=true
  [ "$ROLLED_BACK" -eq 1 ] && back=true
  # The step and the problem only when it failed: an upgrade that went well has neither (STEP and PROBLEM still hold
  # the last step's defaults then, which a reader would take for what went wrong).
  local failed=""
  [ "$ok" = true ] || failed="$(printf ',"step":"%s","problem":"%s"' "$STEP" "$PROBLEM")"
  printf '{"at":%s000,"ok":%s,"version":"%s"%s,"rolledBack":%s,"running":%s}\n' \
    "$(date +%s)" "$ok" "$version" "$failed" "$back" "$running" > "$file.tmp" 2>/dev/null \
    && chown "$NAME:$NAME" "$file.tmp" 2>/dev/null && chmod 600 "$file.tmp" && mv -f "$file.tmp" "$file" || rm -f "$file.tmp"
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
# What is said at the end for a home linked to the account and run again without an install code: upgraded, or the
# very version already here left running (SAME=1); either way the phone is paired already. $1: how it is reached
# (direct or relay), $2: its address.
linked_again() {
  if [ "${SAME:-0}" -eq 1 ]; then
    if [ "$1" = direct ]; then echo "    这个版本已经装好并在运行，仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    This version is already installed and running; still linked to your account at $2. The app reconnects by itself; no need to pair again."
    else echo "    这个版本已经装好并在运行，仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    This version is already installed and running; still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
  elif [ "$1" = direct ]; then echo "    已升级，仍挂在你的账号下，网址 $2。App 会自己连上，不用重新配对。"; echo "    Upgraded; still linked to your account at $2. The app reconnects by itself; no need to pair again."
  else echo "    已升级，仍挂在你的账号下，经中继连接。App 会自己连上，不用重新配对。"; echo "    Upgraded; still linked to your account, reached through the relay. The app reconnects by itself; no need to pair again."; fi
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
# A download into $2, its progress said each second when the address tells its size (curl's own exit status kept).
download_with_progress() {
  local url=$1 out=$2 total pid size
  shift 2
  total="$(curl -fsIL --connect-timeout 10 --max-time 15 "$url" 2>/dev/null | tr -d '\r' | awk 'tolower($1) == "content-length:" { n = $2 } END { print n }' || true)"
  progress downloading
  curl "$@" -o "$out" "$url" &
  pid=$!
  if [[ "$total" =~ ^[0-9]+$ ]] && [ "$total" -gt 0 ]; then
    while kill -0 "$pid" 2>/dev/null; do
      size="$(wc -c 2>/dev/null < "$out" | tr -d " " || true)"
      progress downloading "$(awk -v s="${size:-0}" -v t="$total" 'BEGIN { p = s / t; if (p > 1) p = 1; printf "%.3f", p }')"
      sleep 1
    done
  fi
  wait "$pid"
}
# Before an upgrade takes its place (the home stopped, the old program still there): the data folder, as it is, in one
# archive under $DATA/upgrade-snapshots (beside the data, never in it; --purge takes it with the rest), named by the
# version it was and when. What can be fetched again is left out: the desktop images and other tools, the local vector
# model, caches. The two newest are kept. Never stops the upgrade: with too little room, or a failure making it, the
# upgrade goes on and says so. A fresh installation has nothing to keep; the very version run again is not upgraded.
SNAPSHOT=""
SNAPSHOT_EXCLUDE="tools models cache"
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
  set -- ; for part in $SNAPSHOT_EXCLUDE; do set -- "$@" "--exclude=data/$part"; done
  if tar -C "$DATA" "$@" -czf "$file.part" data 2>/dev/null && chmod 600 "$file.part" && mv -f "$file.part" "$file"; then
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
    echo "      sudo mv $DATA/data.before-restore/tools $DATA/data.before-restore/models $DATA/data/ 2>/dev/null"
    echo "      sudo systemctl start $UNIT"
  else
    rm -f "$file.part"
    echo "    警告：升级前的数据备份没有做成（磁盘可能满了），这次升级不做备份，照常进行。"
    echo "    Warning: the copy of the data from before the upgrade could not be made (the disk may be full); the upgrade goes on without it."
  fi
}
finish() {
  code=$?
  [ "$code" -eq 0 ] || { report "$STEP" "$PROBLEM"; rollback; }
  if [ "$UNINSTALL" -ne 1 ]; then if [ "$code" -eq 0 ]; then upgrade_result true; else upgrade_result false; fi; fi
  [ -z "${DATA:-}" ] || rm -f "$DATA/data/nebulium/upgrade-progress.json" 2>/dev/null || true
  [ -z "$WORK" ] || rm -rf "$WORK"
  exit "$code"
}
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
if [ -z "$BUNDLE" ] && [ -n "$HERE" ] && [ "$HERE_REAL" != "$PREFIX_REAL" ] && [ -f "$HERE/app/cli.js" ] && [ -x "$HERE/node/bin/node" ]; then
  SRC="$HERE"
else
  WORK="$(mktemp -d)"
  if [ -z "$BUNDLE" ]; then
    # No bundle named: the current release. Which version it is and what each bundle hashes to comes from our site
    # (the list is three lines: "version X", "linux-x64 HASH", "linux-arm64 HASH"); the bundle itself from our
    # download host, and from GitHub when that cannot be reached. The hash is never taken from where the bundle is.
    command -v curl >/dev/null 2>&1 || die "curl is needed to download the bundle"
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
      progress verifying
      echo "$SHA256  $WORK/bundle.tar.gz" | sha256sum -c - >/dev/null 2>&1
    }
    read_list "$RELEASE_LIST" || read_list "$RELEASE_LIST_FALLBACK" \
      || die "could not read the current release from $RELEASE_LIST or $RELEASE_LIST_FALLBACK; download a bundle yourself and pass --bundle FILE"
    FILE="nebulium-runtime-$LATEST-linux-$ARCH.tar.gz"
    say "downloading Nebulium $LATEST"
    fetch_bundle "$DOWNLOAD_BASE/$LATEST/$FILE" \
      || { say "the main download address did not have it; trying GitHub"; fetch_bundle "$DOWNLOAD_FALLBACK/v$LATEST/$FILE"; } \
      || die "the bundle could not be downloaded, or is not the one the release list names; download it yourself and pass --bundle FILE"
  elif [[ "$BUNDLE" =~ ^https:// ]]; then
    command -v curl >/dev/null 2>&1 || die "curl is needed to download the bundle"
    say "downloading $BUNDLE"
    download_with_progress "$BUNDLE" "$WORK/bundle.tar.gz" -fL --retry 3 --connect-timeout 20
    if [ -z "$SHA256" ]; then
      # A checksum from beside the bundle catches a damaged download, not a replaced bundle; --sha256 does both.
      SHA256="$(curl -fsL --retry 3 --connect-timeout 20 "$BUNDLE.sha256" | awk '{print $1}' || true)"
      [ -n "$SHA256" ] || die "no checksum for the bundle: pass --sha256, or publish <bundle>.sha256 beside it"
    fi
  else
    [[ "$BUNDLE" != http://* ]] || die "the bundle address must be https"
    [ -f "$BUNDLE" ] || die "no such bundle file: $BUNDLE"
    cp "$BUNDLE" "$WORK/bundle.tar.gz"
  fi
  if [ -n "$SHA256" ]; then
    progress verifying
    [[ "$SHA256" =~ ^[0-9a-fA-F]{64}$ ]] || die "--sha256 takes 64 hex characters"
    echo "$SHA256  $WORK/bundle.tar.gz" | sha256sum -c - >/dev/null 2>&1 || die "the bundle's checksum does not match"
  fi
  mkdir "$WORK/unpacked"
  # Nothing in the bundle may land outside its own folder, and nothing in it keeps an owner from the build machine.
  if tar -tzf "$WORK/bundle.tar.gz" | grep -Eq '(^|/)\.\.(/|$)|^/'; then die "that file is not a Nebulium bundle"; fi
  tar -xzf "$WORK/bundle.tar.gz" -C "$WORK/unpacked" --strip-components=1 --no-same-owner --no-same-permissions
  SRC="$WORK/unpacked"
  [ -f "$SRC/app/cli.js" ] && [ -x "$SRC/node/bin/node" ] || die "that file is not a Nebulium bundle"
fi
BUNDLE_TARGET="$(sed -n 3p "$SRC/VERSION" 2>/dev/null || true)"
[ "$BUNDLE_TARGET" = "linux-$ARCH" ] || die "this bundle is for ${BUNDLE_TARGET:-another platform}; this server needs linux-$ARCH"
"$SRC/node/bin/node" -e 'process.exit(0)' || die "the bundled Node does not run on this server (too old a system?)"

# --- ports: free, or held by this very home ---
unit_pids() { systemctl show -p ControlGroup --value "$UNIT" 2>/dev/null | { read -r group; [ -n "$group" ] && cat "/sys/fs/cgroup$group/cgroup.procs" 2>/dev/null || true; }; }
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
  printf '%s\n' "$MANIFEST_MARK" > "$MANIFEST"
  chmod 640 "$MANIFEST"; chown root:"$NAME" "$MANIFEST"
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
  local zip="$1" url
  for url in "$BROWSER_MIRROR/chrome-for-testing/$CHROME_VERSION/$CHROME_PLATFORM/chrome-$CHROME_PLATFORM.zip" \
             "https://cdn.npmmirror.com/binaries/chrome-for-testing/$CHROME_VERSION/$CHROME_PLATFORM/chrome-$CHROME_PLATFORM.zip" \
             "https://storage.googleapis.com/chrome-for-testing-public/$CHROME_VERSION/$CHROME_PLATFORM/chrome-$CHROME_PLATFORM.zip"; do
    rm -f "$zip"
    # A source slower than 50 kB/s for a minute is given up for the next one.
    curl -fsSL --retry 2 --connect-timeout 20 --speed-limit 51200 --speed-time 60 -o "$zip" "$url" 2>/dev/null || continue
    [ "$(stat -c %s "$zip" 2>/dev/null)" = "$CHROME_BYTES" ] || continue
    echo "$CHROME_SHA  $zip" | sha256sum -c - >/dev/null 2>&1 && return 0
  done
  return 1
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
rm -rf "$PREFIX/app.new" "$PREFIX/node.new"
cp -R "$SRC/app" "$PREFIX/app.new"
cp -R "$SRC/node" "$PREFIX/node.new"
chown -R root:root "$PREFIX/app.new" "$PREFIX/node.new"
chmod -R go-w "$PREFIX/app.new" "$PREFIX/node.new"
# Nebulium Mind installed apart from the runtime (nebulium/mind-bridge/installed.ts): the home itself puts a newer Mind
# here, one folder per version, and loads it at its next start; kept across upgrades of the runtime.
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
if systemctl is-active --quiet "$UNIT"; then WAS_ACTIVE=1; fi
# The very version that runs here (the same command run a second time, as a person does when pairing seems slow): the
# running home is left alone, so a phone pairing with it is not cut off. What is missing is still put in place, the
# unit is written again, and the home is started again only if its unit changed. A claim given again reaches the
# running home through its claim file (nebulium/reach: it looks every few seconds and hands the app a new pairing).
SAME=0
if [ "$EXISTING" -eq 1 ] && [ "$WAS_ACTIVE" -eq 1 ] && [ -d "$PREFIX/app" ] && [ -d "$PREFIX/node" ] && cmp -s "$SRC/VERSION" "$PREFIX/VERSION"; then
  SAME=1
  rm -rf "$PREFIX/app.new" "$PREFIX/node.new"
fi
if [ "$EXISTING" -eq 1 ]; then
  rm -rf "$PREFIX/app.prev" "$PREFIX/node.prev" "$PREFIX/VERSION.prev" "$PREFIX/unit.prev" "$PREFIX/manifest.prev"
  [ ! -f "$UNIT_FILE" ] || cp "$UNIT_FILE" "$PREFIX/unit.prev"
  cp "$MANIFEST" "$PREFIX/manifest.prev"
  [ ! -f "$PREFIX/VERSION" ] || cp "$PREFIX/VERSION" "$PREFIX/VERSION.prev"
fi
if [ "$SAME" -eq 1 ]; then
  say "Nebulium $(sed -n 1p "$PREFIX/VERSION") is already installed and running here: it is left running"
else
  SWAPPED=1
  if [ "$WAS_ACTIVE" -eq 1 ]; then progress stopping; say "stopping the running home to upgrade it"; systemctl stop "$UNIT"; fi
  progress backingUp
  snapshot_data
  progress installing
  for part in app node; do
    [ ! -e "$PREFIX/$part" ] || mv "$PREFIX/$part" "$PREFIX/$part.prev"
    mv "$PREFIX/$part.new" "$PREFIX/$part"
  done
  cp "$SRC/VERSION" "$PREFIX/VERSION"
fi
[ "$SRC/install.sh" -ef "$PREFIX/install.sh" ] || cp "$SRC/install.sh" "$PREFIX/install.sh"
chmod 755 "$PREFIX/install.sh"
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

cat > "$MANIFEST" <<MANIFESTFILE
$MANIFEST_MARK
PORT=$PORT
REACH=$REACH
REACH_ARG=$REACH_ARG
SANDBOX=$SANDBOX
RELAY_ONLY=$RELAY_ONLY
BROWSER=$BROWSER
DESKTOP=$DESKTOP
MANIFESTFILE
chmod 640 "$MANIFEST"; chown root:"$NAME" "$MANIFEST"

say "writing $UNIT_FILE"
cat > "$UNIT_FILE" <<UNITFILE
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
UMask=0077
$CAPS

[Install]
WantedBy=multi-user.target
UNITFILE
chmod 644 "$UNIT_FILE"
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
RESTARTED=0
if [ "$SAME" -eq 1 ] && [ -f "$PREFIX/unit.prev" ] && cmp -s "$UNIT_FILE" "$PREFIX/unit.prev"; then
  : # left running (above): nothing of it changed
else
  systemctl restart "$UNIT"
  RESTARTED=1
fi

# Ready means: this unit is running, and the program answering on the port is one of this unit's own processes.
say "waiting for the home to answer"
READY=0
for _ in $(seq 1 60); do
  systemctl is-active --quiet "$UNIT" || break
  if port_free_or_ours "$PORT" && [ -n "$(ss -Hltn "sport = :$PORT" 2>/dev/null)" ] \
     && "$PREFIX/node/bin/node" -e "fetch('http://127.0.0.1:$PORT/api/health').then(async r=>process.exit(r.ok&&(await r.json()).app==='openmausbot'?0:1),()=>process.exit(1))" 2>/dev/null; then
    READY=1; break
  fi
  sleep 1
done
if [ "$READY" -ne 1 ]; then
  echo "install.sh: the home did not start. Its last lines:" >&2
  journalctl -u "$UNIT" -n 30 --no-pager >&2 || true
  exit 1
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
# The new version runs: the installation stands, and the copy kept for a failed start is no longer needed.
SWAPPED=0
rm -rf "$PREFIX/app.prev" "$PREFIX/node.prev" "$PREFIX/VERSION.prev" "$PREFIX/unit.prev" "$PREFIX/manifest.prev"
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
