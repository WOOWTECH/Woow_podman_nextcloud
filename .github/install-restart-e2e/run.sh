#!/usr/bin/env bash
# shellcheck disable=SC2317 # the check functions below run through check(), an indirect call
# .github/install-restart-e2e/run.sh: the update path's step 3 - scripts/install.sh of a newer tree over a running
# 19a7609 install, which restarts nextcloud-office and nextcloud-gateway - repeated on a throwaway GitHub-hosted
# Ubuntu 24.04 runner (rootless Podman 4.9.3, netavark 1.4.0, Quadlet under systemd --user with linger), with the
# bridge, the app's neighbour (ARP) entry for the bridge address, DNS from the app and from the rootless network
# namespace, status.php and occ status watched while it runs.
#
# CI ONLY. It changes the machine it runs on (apt, sudo, a dummy network interface, linger, systemd --user, podman
# images, secrets and networks, neighbour entries in a container) and refuses to run anywhere but on a
# GitHub-hosted runner.
#
#   run.sh <phase> [args]
#
#   prep userenv images trees base   packages, user manager, public images by digest, the 19a7609 and 284266a
#                                    trees, a fresh install of 19a7609
#   base-checkout           a fresh install of this checkout instead (what golden-image builds and new devices run):
#                           its first pin finds no network, the second runs after the units start, the gateway's
#                           ExecStartPre pins at its very first start, app_wait_ready waits through Nextcloud's initial
#                           install, occ and richdocuments run on a new instance; bridge and app watched from creation
#   samples <kind> <count>  each sample: 19a7609 running on a new (unpinned) bridge, then install.sh of
#                             before         284266a                (maint/image-v1 without this fix)
#                             pinned-before  284266a, the bridge pinned first with this branch's app_pin_bridge_mac
#                             after          this checkout
#                             after-over-284266a  this checkout, after 284266a ran over that 19a7609 (step 3 as it
#                                            is; it may stop silently): it restarts the gateway only
#                           or, after base-checkout (no reset in between):
#                             fresh-restart  this checkout with a comment added to the office and gateway units, then
#                                            this checkout again, and so on: each install.sh restarts exactly those two
#                                            on the bridge the fresh install created
#                           A sample whose reset fails is not counted, and the phase fails unless all were counted.
#   mechanism <count>       single restarts of the gateway or office; the guess beforehand (does the port with the
#                           app's cached gateway address leave?) is a heuristic: the analysis applies the corrected
#                           model (any bridge address change while the app caches the old address strands it)
#   macopt                  does podman 4.9.3 / netavark 1.4.0 take a MAC address in a network definition?
#   fullstart <count>       the whole stack stopped (its bridge goes with the last container) and started again, as at
#                           boot: the new bridge pinned by the gateway's start, joins and outages after the app answered
#   negative                a stale (permanent) neighbour entry in the app, what a bridge MAC change leaves behind:
#                           app_occ_retry with a 5 s bound must fail and print occ's error; the default bound and
#                           install.sh must ride the stall out
#   silent                  the same stall started the moment install.sh's wait for the app is over: 284266a exits 1
#                           without a word (the defect); this checkout with a 5 s bound stops with occ's error, with
#                           the default bound it retries and finishes
#   lifecycle               backup.sh, backup.sh --cold, restore.sh --with-html, upgrade.sh of this checkout: the
#                           bridge's address compared before and after (hot steps keep it); after a step that stops the
#                           stack, a gateway journal line from the step names the new bridge's address
#   final                   state, logs, scrub (generated passwords), samples table
#
# Results go to $E2E_WORK/results (uploaded after the scrub). The run's generated throwaway passwords stay in
# $E2E_WORK/private (never uploaded); each is masked in the job log with ::add-mask:: before any use.
set -euo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted ]]; then
  echo 'run.sh: CI only (a GitHub-hosted runner): it changes the machine it runs on' >&2
  exit 2
fi
HERE=$(cd -- "${BASH_SOURCE[0]%/*}" && pwd -P)
REPO=$(cd -- "$HERE/../.." && pwd -P)
WORK=${E2E_WORK:?set E2E_WORK to a scratch directory}
RES=$WORK/results
PRIV=$WORK/private
LAN_IP=192.0.2.10
PUBLIC_URL=http://$LAN_IP:18081
LOCAL_URL=http://127.0.0.1:18081
C19=19a76095e00f80167453856295c0b26b4f38beae  # what the reference devices run (first image)
C284=284266aa33c1e56ba569f82ee1e0e83afcee1c22 # maint/image-v1 without this fix (the update path's step 3)
T19=$WORK/tree-19a7609
T284=$WORK/tree-284266a
TMOD=$WORK/tree-modified # this checkout with a comment added to the office and gateway units (fresh-restart)
DNS_NAME=nextcloud-db.dns.podman
STALE_MAC=00:00:5e:00:53:01 # documentation range (RFC 7042): no port on the bridge has it
CONTAINERS=(nextcloud-db nextcloud-redis nextcloud-app nextcloud-office nextcloud-gateway)
PINNED_IMAGES=(
  'nextcloud-db docker.io/pgvector/pgvector@sha256:eac621400b7b7ff52493883e41e930e3d104695fea5b68cc0c42370cf7880067 9b05db12a35460fff0587e009f9326e414a53e9484555547f96d214a2ba98ef7 docker.io/pgvector/pgvector:0.8.6-pg16'
  'nextcloud-redis docker.io/library/redis@sha256:de4d18872bf67ad0bd62224a712263975ca1d53b9b1d0d5d076082e7fa887890 d1e21a26915a35a6eb5d820018cd55adfcda02e02f7d629e1f42df397d5494ad docker.io/library/redis:8.10.1-alpine'
  'nextcloud-office docker.io/collabora/code@sha256:b1845bd69719363b8cb9e93c71b1b22baaceacb45bcdd83b130e31ee6edaf6f0 a35ff1de149aeae0b1c9ecc83ab9406bd14a788cd61284e95b88b602df4a6ba3 docker.io/collabora/code:26.04.4.2.1'
  'nextcloud-gateway docker.io/nginxinc/nginx-unprivileged@sha256:f7d0d0f2ebc0486dc110278672b9073f7fd641e58376b112b0c8865cf36d2e36 696695300a3c18a324c07ecb41f220e8c470302148b0378770cf5c70e6458ea0 docker.io/nginxinc/nginx-unprivileged:1.29.3-alpine'
)
FAILED=0
SAMPLES_MEASURED=0

say() { printf '\n=== %s\n' "$*"; }
stamp() { date +%s.%N; }
nw() { python3 -I "$HERE/netwatch.py" "$@"; }
record() { # record <phase> <name> <pass|fail|info> <detail>
  python3 -I - "$RES/checks.jsonl" "$@" <<'PY'
import json, sys, time
path, phase, name, result, detail = sys.argv[1:6]
with open(path, 'a') as out:
    out.write(json.dumps({'time': time.strftime('%H:%M:%S'), 'phase': phase, 'name': name, 'result': result,
                          'detail': detail[-6000:]}) + '\n')
PY
}
check() { # check <phase> <name> <command...>: a must-pass check; the command's output is its detail
  local phase=$1 name=$2 out rc result
  shift 2
  if out=$("$@" 2>&1); then rc=0; else rc=$?; fi
  if ((rc == 0)); then result=pass; else result=fail; FAILED=1; fi
  printf '[%s] %s: %s\n' "$result" "$phase" "$name"
  printf '%s\n' "$out" | tail -n 30 | sed 's/^/    /'
  record "$phase" "$name" "$result" "$out"
}
info() { # info <phase> <name> <detail>
  printf '[info] %s: %s\n' "$1" "$2"
  printf '%s\n' "$3" | tail -n 30 | sed 's/^/    /'
  record "$1" "$2" info "$3"
}
gate() {
  if ((FAILED)); then
    echo "phase $1: a must-pass check failed" >&2
    exit 1
  fi
}
occ() { podman exec -u www-data nextcloud-app php occ "$@"; }

# ---- check functions (each prints what it compared) ----------------------------------------------------------
exit_is() { # exit_is <rc> <want: 0 | nonzero>
  printf 'exit code %s (want %s)\n' "$1" "$2"
  if [[ $2 == 0 ]]; then [[ $1 == 0 ]]; else [[ $1 != 0 ]]; fi
}
log_has() { # log_has <file> <extended regex>
  if grep -qE -- "$2" "$1"; then
    grep -E -- "$2" "$1" | tail -n 3
    return 0
  fi
  printf 'not in %s: %s\n' "${1##*/}" "$2"
  tail -n 15 "$1"
  return 1
}
field_is() { # field_is <analysis.json> <python expression on r> <want>
  local got
  got=$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2")
  printf '%s = %s (want %s)\n' "$2" "$got" "$3"
  [[ $got == "$3" ]]
}
field_at_most() { # field_at_most <analysis.json> <python expression on r> <max>
  local got
  got=$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2")
  printf '%s = %s (at most %s)\n' "$2" "$got" "$3"
  python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$got" "$3"
}
field_at_least() { # field_at_least <analysis.json> <python expression on r> <min>: a data guard
  local got
  got=$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2" 2>&1) || got="unreadable: $got"
  printf '%s = %s (at least %s)\n' "$2" "$got" "$3"
  python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$got" "$3" 2>/dev/null
}
pin_before_restart() { # pin_before_restart <install log>: the bridge was pinned before ql_apply_units restarted
  local pin restart
  pin=$(grep -n 'keeps the MAC address' "$1" | head -n1 | cut -d: -f1)
  restart=$(grep -n 'restarting (changed)' "$1" | head -n1 | cut -d: -f1)
  printf 'pin at line %s, restarts at line %s\n' "${pin:-none}" "${restart:-none}"
  grep -E 'keeps the MAC address|restarting \(changed\)' "$1" | head -n 3
  [[ -n $pin && -n $restart ]] && ((pin < restart))
}
units_start_line() { grep -nE 'install\.sh: (restarting \(changed\)|starting):' "$1" | head -n1 | cut -d: -f1; }
pin_skipped_before_start() { # pin_skipped_before_start <install log>: before the units started (a fresh host: no network
  # yet) install.sh neither pinned nor warned about the pin
  local start pin
  start=$(units_start_line "$1")
  pin=$(grep -nE 'keeps the MAC address|could not fix the MAC address|cannot read the bridge name' "$1" | head -n1 | cut -d: -f1)
  printf 'the units start at line %s; the first pin line or pin warning is at line %s\n' "${start:-none}" "${pin:-none}"
  grep -E 'restarting \(changed\)|starting: |keeps the MAC address|could not fix the MAC|cannot read the bridge' "$1" | head -n 4
  [[ -n $start ]] && { [[ -z $pin ]] || ((pin > start)); }
}
pin_after_start() { # pin_after_start <install log> <mac>: install.sh's own pin, after the units started, names this address
  local start line
  start=$(units_start_line "$1")
  line=$(grep -nE 'install\.sh: .*keeps the MAC address' "$1" | head -n1)
  printf 'the units start at line %s; %s\nwant the address %s\n' "${start:-none}" "${line:-no pin line of install.sh}" "$2"
  [[ -n $start && -n $line && $2 != none && $line == *"keeps the MAC address $2"* ]] && ((${line%%:*} > start))
}
same_mac() { # same_mac <before> <after>
  printf 'bridge MAC before %s, after %s\n' "$1" "$2"
  [[ $1 != none && $1 == "$2" ]]
}
gateway_pinned_since() { # gateway_pinned_since <unix time> <mac>: the gateway unit's ExecStartPre logged a pin after that
  # time, and its last such line names this address. Matched by the unit's syslog identifier, not by -u: the pin is a
  # short-lived process, and journald often stores its line without the unit fields (in run 52190801608, 5 of 18 pin
  # lines that the full journal shows at the right moments were not found with -u nextcloud-gateway.service)
  local lines
  lines=$(journalctl --user -t nextcloud-gateway --since "@${1%.*}" -o short-iso-precise --no-pager 2>/dev/null |
    grep -F 'keeps the MAC address' || true)
  printf 'gateway journal since %s (UTC), pin lines:\n%s\nwant the address %s in the last one\n' \
    "$(date -u -d "@${1%.*}" +%H:%M:%S)" "${lines:-(none)}" "$2"
  [[ -n $lines && $2 != none && $(tail -n 1 <<<"$lines") == *"keeps the MAC address $2"* ]]
}
no_containers() {
  local deadline=$((SECONDS + 240)) left
  while :; do
    left=$(podman ps -a --format '{{.Names}}' | grep -xE 'nextcloud-(db|redis|app|office|gateway)' | paste -sd ' ' - || true)
    if [[ -z $left ]]; then
      echo 'no container of the stack is left'
      return 0
    fi
    if ((SECONDS >= deadline)); then
      echo "still there after 240 s: $left"
      return 1
    fi
    sleep 2
  done
}
pull_pinned() { # pull_pinned <reference by digest> <image ID> <tag>
  local n got
  for n in 1 2 3; do
    if podman pull --quiet --arch=amd64 "$1" >/dev/null; then break; fi
    ((n < 3)) || return 1
    sleep 15
  done
  got=$(podman image inspect --format '{{.Id}}' "$1")
  printf '%s -> %s (want %s)\n' "$1" "${got:0:12}" "${2:0:12}"
  [[ $got == "$2" ]] || return 1
  podman tag "$2" "$3" || return 1
  printf 'tagged %s\n' "$3"
}
new_secret() { # new_secret <file>: a throwaway password of this run (written 0600), masked before any use
  python3 -I - "$1" <<'PY'
import os, secrets, string, sys
value = ''.join(secrets.choice(string.ascii_letters + string.digits) for _ in range(32))
print(f'::add-mask::{value}', flush=True)
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
os.write(fd, value.encode())
os.close(fd)
PY
}
set_env_key() { # set_env_key <file> <key> <value>
  python3 -I - "$1" "$2" "$3" <<'PY'
import sys
path, key, value = sys.argv[1:4]
lines = open(path).read().split('\n')
hits = [i for i, line in enumerate(lines) if line.startswith(key + '=')]
if hits:
    lines[hits[-1]] = f'{key}={value}'
else:
    lines.insert(len(lines) - 1 if lines and lines[-1] == '' else len(lines), f'{key}={value}')
open(path, 'w').write('\n'.join(lines))
print(f'{key}={value}')
PY
}
tree_label() {
  case $1 in
    "$T19") echo 19a7609 ;;
    "$T284") echo 284266a ;;
    "$REPO") echo "this checkout ($(git -C "$REPO" rev-parse --short HEAD))" ;;
    "$TMOD") echo "this checkout ($(git -C "$REPO" rev-parse --short HEAD)) with a comment in the office and gateway units" ;;
    *) echo "$1" ;;
  esac
}
make_tmod() { # this checkout with one comment line added to the office and gateway units: install.sh of it restarts
  # exactly those two (as the update path's step 3 does), install.sh of this checkout after it restarts them again
  [[ ! -d $TMOD ]] || return 0
  git -C "$REPO" worktree add --detach "$TMOD" HEAD >/dev/null 2>&1
  local f
  for f in nextcloud-office.container nextcloud-gateway.container; do
    printf '# CI (install-restart-e2e): changed so that install.sh restarts this unit\n' >>"$TMOD/quadlet/$f"
  done
  git -C "$TMOD" diff --stat
}

# ---- the stack's network: bridge, rootless network namespace, app network namespace ---------------------------
bridge_name() { podman network inspect --format '{{.NetworkInterface}}' nextcloud-network 2>/dev/null; }
gateway_ip() { podman network inspect --format '{{range .Subnets}}{{.Gateway}}{{end}}' nextcloud-network 2>/dev/null; }
ctr_pid() { podman inspect --format '{{.State.Pid}}' "$1" 2>/dev/null; }
netns_pid() { # netns_pid <bridge>: a process inside the rootless network namespace (the one holding the bridge)
  local pid
  for pid in $(pgrep -u "$(id -u)" -x aardvark-dns || true) $(pgrep -u "$(id -u)" || true); do
    if sudo nsenter -t "$pid" -n ip link show dev "$1" >/dev/null 2>&1; then
      echo "$pid"
      return 0
    fi
  done
  return 1
}
netns_id() { # the rootless network namespace's identity (net:[inode]): a stop of the whole stack replaces it
  [[ -n ${NS_PID:-} ]] || { echo none; return 0; }
  sudo readlink "/proc/$NS_PID/ns/net" 2>/dev/null || echo unknown
}
in_ns() { sudo nsenter -t "$NS_PID" -n "$@"; }
in_app() { sudo nsenter -t "$APP_PID" -n "$@"; }
assign_type() { # the bridge's addr_assign_type: 1 random (the kernel moves it with its ports), 3 set (kept)
  [[ -n ${NS_PID:-} ]] || { echo none; return 0; }
  # shellcheck disable=SC2016 # expanded by the inner sh
  sudo nsenter -t "$NS_PID" -n unshare -m sh -c 'mount -t sysfs sysfs /sys && cat "/sys/class/net/$1/addr_assign_type"' sh "$BR" 2>/dev/null || echo unknown
}
bridge_mac() {
  [[ -n ${NS_PID:-} ]] || { echo none; return 0; }
  in_ns ip -j link show dev "$BR" 2>/dev/null | python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0]["address"])' 2>/dev/null || echo none
}
app_cached_gw() { # the app's neighbour entry for the bridge address: lladdr state
  in_app ip -j -4 neigh show "$GW" 2>/dev/null | python3 -I -c '
import json, sys
rows = json.load(sys.stdin)
print(" ".join([rows[0].get("lladdr", "none"), "/".join(rows[0].get("state", []))]) if rows else "none none")' 2>/dev/null || echo 'none none'
}
port_owner() { # port_owner <mac> <ifmap file>: the container whose bridge port has this MAC address
  in_ns ip -j link show master "$BR" 2>/dev/null | python3 -I -c '
import json, sys
mac, ifmap = sys.argv[1], sys.argv[2]
names = {}
for line in open(ifmap):
    parts = line.split()
    if len(parts) >= 2 and parts[0].isdigit():
        names[int(parts[0])] = parts[1]
hits = [p["ifindex"] for p in json.load(sys.stdin) if p.get("address") == mac]
print(names.get(hits[0], "ifindex %s" % hits[0]) if hits else "no-port")' "$1" "$2" 2>/dev/null || echo unknown
}
facts() { # facts <dir> <when>: bridge, namespaces, ports and the app's neighbour table; sets BR GW NS_PID APP_PID
  local dir=$1 when=$2 c pid link
  BR=$(bridge_name || true) GW=$(gateway_ip || true)
  NS_PID=$(netns_pid "$BR" || true)
  APP_PID=$(ctr_pid nextcloud-app || true)
  [[ $APP_PID =~ ^[1-9][0-9]*$ ]] || APP_PID=''
  : >"$dir/ifmap-$when.txt"
  for c in "${CONTAINERS[@]}"; do
    pid=$(ctr_pid "$c" || true)
    [[ $pid =~ ^[1-9][0-9]*$ ]] || continue
    link=$(sudo nsenter -t "$pid" -n ip -j link show eth0 2>/dev/null |
      python3 -I -c 'import json, sys; print(json.load(sys.stdin)[0].get("link_index", "?"))' 2>/dev/null || echo '?')
    printf '%s %s %s\n' "$link" "$c" "$(podman inspect --format '{{.Id}}' "$c" | cut -c1-12)" >>"$dir/ifmap-$when.txt"
  done
  {
    echo "bridge ${BR:-none} gateway ${GW:-none} rootless-netns pid ${NS_PID:-none} app pid ${APP_PID:-none}"
    echo "bridge addr_assign_type $(assign_type)"
    if [[ -n $NS_PID ]]; then
      in_ns ip -br link show dev "$BR"
      in_ns ip -br link show master "$BR"
    fi
    cat "$dir/ifmap-$when.txt"
    if [[ -n $APP_PID ]]; then
      echo 'app neighbour table:'
      in_app ip -4 neigh show
      echo 'app /etc/resolv.conf:'
      podman exec nextcloud-app cat /etc/resolv.conf
    fi
    for f in "$XDG_RUNTIME_DIR"/containers/networks/aardvark-dns/*; do
      [[ -f $f ]] && { echo "aardvark-dns config ${f##*/}:"; cat "$f"; }
    done
  } >"$dir/facts-$when.txt" 2>&1 || true
}

# ---- monitors -------------------------------------------------------------------------------------------------
MON_PIDS=() EVENTS_PID='' STOP=''
start_monitors() { # start_monitors <dir>
  local dir=$1
  STOP=$dir/.stop
  rm -f "$STOP"
  MON_PIDS=()
  nw http --url "$LOCAL_URL/status.php" --out "$dir/status.jsonl" --stop "$STOP" &
  MON_PIDS+=($!)
  # MON_OCC=0: no occ watcher. During Nextcloud's initial install an occ run of its own could write config.php
  # (an instance ID) between the writes of the entrypoint's occ maintenance:install.
  if [[ ${MON_OCC:-1} == 1 ]]; then
    nw occ --timeout 60 --out "$dir/occ.jsonl" --stop "$STOP" &
    MON_PIDS+=($!)
  fi
  podman events --format json >"$dir/podman-events.jsonl" 2>&1 &
  EVENTS_PID=$!
  if [[ -n $NS_PID ]]; then
    sudo nsenter -t "$NS_PID" -n python3 -I "$HERE/netwatch.py" bridge --dev "$BR" --out "$dir/bridge.jsonl" --stop "$STOP" &
    MON_PIDS+=($!)
    sudo nsenter -t "$NS_PID" -n python3 -I "$HERE/netwatch.py" dns --server "$GW" --name "$DNS_NAME" --out "$dir/dns-ns.jsonl" --stop "$STOP" &
    MON_PIDS+=($!)
    sudo nsenter -t "$NS_PID" -n python3 -I "$HERE/netwatch.py" spawn --out "$dir/ipmonitor-rootless-netns.txt" --stop "$STOP" -- ip -o monitor link neigh &
    MON_PIDS+=($!)
  fi
  if [[ -n $APP_PID ]]; then
    sudo nsenter -t "$APP_PID" -n python3 -I "$HERE/netwatch.py" neigh --dst "$GW" --out "$dir/neigh-app.jsonl" --stop "$STOP" &
    MON_PIDS+=($!)
    sudo nsenter -t "$APP_PID" -n python3 -I "$HERE/netwatch.py" dns --server "$GW" --name "$DNS_NAME" --out "$dir/dns-app.jsonl" --stop "$STOP" &
    MON_PIDS+=($!)
    sudo nsenter -t "$APP_PID" -n python3 -I "$HERE/netwatch.py" spawn --out "$dir/ipmonitor-app.txt" --stop "$STOP" -- ip -o monitor neigh &
    MON_PIDS+=($!)
    sudo nsenter -t "$APP_PID" -n python3 -I "$HERE/netwatch.py" spawn --max-lines 40000 --out "$dir/tcpdump-app.txt" --stop "$STOP" -- \
      tcpdump -i eth0 -p -n -e -tt -l -Z root 'arp or udp port 53' &
    MON_PIDS+=($!)
  fi
  sleep 2
}
late_watch() { # late_watch <dir>: run in the background after start_monitors, when a start of the whole stack is to
  # come (no bridge, no app yet): starts the bridge and rootless-netns DNS monitors as soon as aardvark-dns serves a
  # network that has the bridge, and the app's neighbour and DNS monitors as soon as the app container runs
  local dir=$1 br='' gw='' ns='' app='' pid
  local -a pids=()
  while [[ ! -e $STOP ]]; do
    if [[ -z $br || -z $gw ]]; then
      br=$(bridge_name || true) gw=$(gateway_ip || true)
    fi
    if [[ -n $br && -n $gw && -z $ns ]]; then
      for pid in $(pgrep -u "$(id -u)" -x aardvark-dns || true); do
        if sudo nsenter -t "$pid" -n ip link show dev "$br" >/dev/null 2>&1; then
          ns=$pid
          break
        fi
      done
      if [[ -n $ns ]]; then
        printf '%s bridge %s in the rootless network namespace of pid %s\n' "$(stamp)" "$br" "$ns" >>"$dir/late-watch.txt"
        sudo nsenter -t "$ns" -n python3 -I "$HERE/netwatch.py" bridge --dev "$br" --out "$dir/bridge.jsonl" --stop "$STOP" &
        pids+=($!)
        sudo nsenter -t "$ns" -n python3 -I "$HERE/netwatch.py" dns --server "$gw" --name "$DNS_NAME" --out "$dir/dns-ns.jsonl" --stop "$STOP" &
        pids+=($!)
      fi
    fi
    if [[ -n $gw && -z $app ]]; then
      pid=$(ctr_pid nextcloud-app || true)
      if [[ $pid =~ ^[1-9][0-9]*$ ]]; then
        app=$pid
        printf '%s app container pid %s\n' "$(stamp)" "$app" >>"$dir/late-watch.txt"
        sudo nsenter -t "$app" -n python3 -I "$HERE/netwatch.py" neigh --dst "$gw" --out "$dir/neigh-app.jsonl" --stop "$STOP" &
        pids+=($!)
        sudo nsenter -t "$app" -n python3 -I "$HERE/netwatch.py" dns --server "$gw" --name "$DNS_NAME" --out "$dir/dns-app.jsonl" --stop "$STOP" &
        pids+=($!)
      fi
    fi
    sleep 0.2
  done
  for pid in "${pids[@]}"; do wait "$pid" 2>/dev/null || true; done
}
stop_monitors() { # stop_monitors <dir>
  local pid
  touch "$STOP"
  for pid in "${MON_PIDS[@]}"; do wait "$pid" 2>/dev/null || true; done
  if [[ -n $EVENTS_PID ]]; then
    kill "$EVENTS_PID" 2>/dev/null || true
    wait "$EVENTS_PID" 2>/dev/null || true
  fi
  MON_PIDS=() EVENTS_PID=''
  sudo chown -R "$(id -u):$(id -g)" "$1"
}
collect_logs() { # collect_logs <dir> <since: unix time>
  local dir=$1 since=${2%.*} c
  journalctl --user --since "@$since" -o short-iso-precise --no-pager >"$dir/journal-user.txt" 2>&1 || true
  # the files belong to the runner user: only journalctl runs as root (SC2024 is about that on purpose)
  # shellcheck disable=SC2024
  sudo journalctl -k --since "@$since" -o short-iso-precise --no-pager >"$dir/journal-kernel.txt" 2>&1 || true
  # shellcheck disable=SC2024
  sudo journalctl --since "@$since" -o short-iso-precise --no-pager SYSLOG_IDENTIFIER=aardvark-dns \
    >"$dir/journal-aardvark-dns.txt" 2>&1 || true
  for c in "${CONTAINERS[@]}"; do
    podman logs -t --since "$(date -u -d "@$since" +%Y-%m-%dT%H:%M:%SZ)" "$c" 2>&1 | tail -n 3000 >"$dir/log-$c.txt" || true
  done
  podman exec nextcloud-app tail -n 200 /var/www/html/data/nextcloud.log >"$dir/nextcloud-log.jsonl" 2>&1 || true
}
write_markers() { # write_markers <dir> key=value...
  python3 -I - "$@" <<'PY'
import json, sys
path = sys.argv[1] + '/markers.json'
data = {}
for item in sys.argv[2:]:
    key, _, value = item.partition('=')
    if key == 'rc' or key.startswith('t_'):
        for cast in (int, float):
            try:
                value = cast(value)
                break
            except ValueError:
                pass
    data[key] = value
json.dump(data, open(path, 'w'), indent=1)
PY
}

# ---- the stack ------------------------------------------------------------------------------------------------
settle() { # settle <log>: status.php and occ status twice in a row and Collabora's discovery served (600 s), then 45 s
  local deadline=$((SECONDS + 600)) good=0
  while ((SECONDS < deadline)); do
    if curl -fsS -m 10 "$LOCAL_URL/status.php" 2>/dev/null | grep -q '"installed":true' && occ status >/dev/null 2>&1 &&
      curl -fsS -m 10 "$PUBLIC_URL/hosting/discovery" 2>/dev/null | grep -q '<wopi-discovery'; then
      good=$((good + 1))
      ((good < 2)) || break
    else
      good=0
    fi
    sleep 3
  done
  if ((good < 2)); then
    echo "the stack did not settle within 600 s" >>"$1"
    return 1
  fi
  echo "settled; idle 45 s" >>"$1"
  sleep 45
}
reset_to_base() { # reset_to_base <dir>: 19a7609 running on a new bridge, as on a device that never ran this fix
  local dir=$1 rc n
  if [[ -e $WORK/base-fresh ]]; then
    rm -f "$WORK/base-fresh"
    echo 'the fresh 19a7609 install of this job (its bridge was never pinned)' >"$dir/reset.log"
  else
    {
      echo 'stopping nextcloud.target: the bridge and the rootless network namespace go with the last container'
      systemctl --user stop nextcloud-cron.timer nextcloud.target || true
      no_containers || return 1
    } >"$dir/reset.log" 2>&1
    for n in 1 2; do
      if (cd "$T19" && scripts/install.sh) >"$dir/reset-install-$n.log" 2>&1; then rc=0; else rc=$?; fi
      echo "19a7609 install.sh run $n: exit code $rc" >>"$dir/reset.log"
      ((rc != 0)) || break
    done
    ((rc == 0)) || return 1
  fi
  settle "$dir/reset.log"
}

# ---- phases ---------------------------------------------------------------------------------------------------
phase_prep() {
  mkdir -p "$RES" "$PRIV"
  chmod 700 "$PRIV"
  say 'runner'
  {
    printf 'os: %s\n' "$(lsb_release -ds)"
    printf 'kernel: %s\n' "$(uname -r)"
    printf 'cpus: %s\n' "$(nproc)"
    free -m | awk 'NR == 2 { print "memory_mib: " $2 }'
    printf 'systemd: %s\n' "$(systemctl --version | head -n 1)"
    printf 'commit: %s\n' "$(git -C "$REPO" rev-parse HEAD)"
  } | tee "$RES/runner.txt"
  say 'packages: rootless Podman (Ubuntu 24.04 ships 4.9.3, netavark 1.4.0) and what it needs'
  # The log belongs to the runner user: only apt-get runs as root (SC2024 is about that on purpose).
  # shellcheck disable=SC2024
  if ! sudo apt-get update -q >"$RES/apt.log" 2>&1; then
    tail -n 30 "$RES/apt.log"
    exit 1
  fi
  # shellcheck disable=SC2024
  if ! sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q podman dbus-user-session uidmap slirp4netns passt \
    netavark aardvark-dns fuse-overlayfs crun catatonit tcpdump >>"$RES/apt.log" 2>&1; then
    tail -n 30 "$RES/apt.log"
    exit 1
  fi
  dpkg-query -W podman netavark aardvark-dns conmon crun slirp4netns iproute2 systemd 2>&1 | tee -a "$RES/runner.txt"
  check prep 'podman 4.9.3' bash -c "podman --version | grep -F ' 4.9.3'"
  check prep 'netavark 1.4.0 and aardvark-dns 1.4.0 (Ubuntu 24.04)' bash -c \
    "dpkg-query -W -f '\${Version}\n' netavark aardvark-dns | tee /dev/stderr | grep -c '^1\.4\.0' | grep -x 2"
  say "a LAN-like address on a dummy interface: $LAN_IP"
  sudo ip link add ci-lan0 type dummy
  sudo ip addr add "$LAN_IP/24" dev ci-lan0
  sudo ip link set ci-lan0 up
  check prep "$LAN_IP is up on ci-lan0" bash -c "ip -brief addr show ci-lan0 | grep -F '$LAN_IP/24'"
  say 'docker.io pulls try the public mirror.gcr.io first (rate limits); every pull is by digest and its image ID checked'
  sudo mkdir -p /etc/containers/registries.conf.d
  sudo tee /etc/containers/registries.conf.d/50-ci-docker-mirror.conf >/dev/null <<'EOF'
[[registry]]
prefix = "docker.io"
location = "docker.io"
[[registry.mirror]]
location = "mirror.gcr.io"
EOF
  gate prep
}

phase_userenv() {
  local uid user i
  uid=$(id -u)
  user=$(id -un)
  if ! grep -q "^$user:" /etc/subuid || ! grep -q "^$user:" /etc/subgid; then
    sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$user"
  fi
  sudo loginctl enable-linger "$user"
  for i in $(seq 1 60); do
    [[ -S /run/user/$uid/systemd/private && -S /run/user/$uid/bus ]] && break
    if ((i == 30)); then
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user daemon-reload || true
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user start dbus.socket || true
    fi
    sleep 1
  done
  export XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus
  printf 'XDG_RUNTIME_DIR=%s\nDBUS_SESSION_BUS_ADDRESS=%s\n' "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" >>"$GITHUB_ENV"
  check userenv 'user manager runs with linger' test -S "/run/user/$uid/systemd/private" -a -S "/run/user/$uid/bus"
  podman system migrate >/dev/null 2>&1 || true
  if ! podman unshare true 2>/dev/null; then
    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
    info userenv 'apparmor_restrict_unprivileged_userns set to 0' 'rootless podman could not create a user namespace'
  fi
  check userenv 'rootless podman creates a user namespace' podman unshare true
  check userenv 'podman 4.9.3 rootless with netavark' bash -c \
    "podman info --format '{{.Version.Version}} rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}}' | grep -x '4.9.3 rootless=true network=netavark'"
  gate userenv
}

phase_images() {
  local line c ref id tag
  for line in "${PINNED_IMAGES[@]}"; do
    read -r c ref id tag <<<"$line"
    check images "$c: $tag pulled by digest, image ID checked" pull_pinned "$ref" "$id" "$tag"
  done
  gate images
}

phase_trees() {
  git -C "$REPO" worktree add --detach "$T19" "$C19" >/dev/null 2>&1
  git -C "$REPO" worktree add --detach "$T284" "$C284" >/dev/null 2>&1
  check trees '19a7609 and 284266a checked out' bash -c "git -C '$T19' rev-parse HEAD; git -C '$T284' rev-parse HEAD"
  check trees 'this checkout descends from 284266a' git -C "$REPO" merge-base --is-ancestor "$C284" HEAD
  info trees 'files this checkout changes against 284266a' "$(git -C "$REPO" diff --stat "$C284" HEAD -- scripts quadlet systemd config)"
  gate trees
}

phase_base() {
  local env=$HOME/.config/nextcloud/nextcloud.env rc n
  say 'throwaway passwords of this run: generated here, masked before any use'
  new_secret "$PRIV/db-password"
  new_secret "$PRIV/admin-password"
  new_secret "$PRIV/office-password"
  podman secret create nextcloud-office-password "$PRIV/office-password" >/dev/null
  say '19a7609 scripts/install.sh, first run: it writes nextcloud.env and stops for the review'
  if (cd "$T19" && scripts/install.sh) >"$RES/base-install-1.log" 2>&1; then rc=0; else rc=$?; fi
  check base 'first run created nextcloud.env' bash -c "test $rc = 0 && test -f '$env'"
  gate base
  set_env_key "$env" HOST_BIND 0.0.0.0
  set_env_key "$env" NEXTCLOUD_PUBLIC_URL "$PUBLIC_URL"
  set_env_key "$env" COLLABORA_SERVER_NAME "$LAN_IP:18081"
  set_env_key "$env" NEXTCLOUD_TRUSTED_DOMAINS "localhost 127.0.0.1 $LAN_IP"
  say '19a7609 scripts/install.sh, second run: app image, units, Nextcloud setup, Office, smoke test'
  for n in 2 3; do
    if (cd "$T19" && scripts/install.sh --db-password-file "$PRIV/db-password" \
      --admin-password-file "$PRIV/admin-password") >"$RES/base-install-$n.log" 2>&1; then rc=0; else rc=$?; fi
    tail -n 25 "$RES/base-install-$n.log"
    ((rc != 0)) || break
    info base "19a7609 install run $n exited $rc; running it again (it is idempotent)" "$(tail -n 15 "$RES/base-install-$n.log")"
  done
  check base '19a7609 installed and healthy' bash -c "test $rc = 0 && grep -F 'is installed and healthy' '$RES/base-install-$n.log'"
  touch "$WORK/base-fresh"
  gate base
}

phase_base_checkout() { # a fresh install of this checkout: the path of golden-image builds and new devices
  local env=$HOME/.config/nextcloud/nextcloud.env dir=$RES/fresh-install rc t_mon t_start t_end mac_after line a log
  mkdir -p "$dir"
  log=$dir/install.log a=$dir/analysis.json
  say 'throwaway passwords of this run: generated here, masked before any use'
  new_secret "$PRIV/db-password"
  new_secret "$PRIV/admin-password"
  new_secret "$PRIV/office-password"
  podman secret create nextcloud-office-password "$PRIV/office-password" >/dev/null
  say "this checkout's scripts/install.sh, first run: it writes nextcloud.env and stops for the review"
  if (cd "$REPO" && scripts/install.sh) >"$dir/install-1.log" 2>&1; then rc=0; else rc=$?; fi
  check fresh-install 'first run created nextcloud.env' bash -c "test $rc = 0 && test -f '$env'"
  gate fresh-install
  set_env_key "$env" HOST_BIND 0.0.0.0
  set_env_key "$env" NEXTCLOUD_PUBLIC_URL "$PUBLIC_URL"
  set_env_key "$env" COLLABORA_SERVER_NAME "$LAN_IP:18081"
  set_env_key "$env" NEXTCLOUD_TRUSTED_DOMAINS "localhost 127.0.0.1 $LAN_IP"
  say "this checkout's scripts/install.sh, second run, once (not repeated): app image, units, Nextcloud's initial install, Office, smoke test"
  t_mon=$(stamp)
  # status.php and podman events from the host; the bridge, the rootless network namespace and the app's network
  # namespace are watched from the moment they exist; no occ watcher during the initial install (start_monitors)
  MON_OCC=0 NS_PID='' APP_PID='' start_monitors "$dir"
  late_watch "$dir" &
  MON_PIDS+=($!)
  t_start=$(stamp)
  if (cd "$REPO" && scripts/install.sh --db-password-file "$PRIV/db-password" \
    --admin-password-file "$PRIV/admin-password") >"$log" 2>&1; then rc=0; else rc=$?; fi
  t_end=$(stamp)
  sleep 30
  stop_monitors "$dir"
  facts "$dir" after
  mac_after=$(bridge_mac)
  collect_logs "$dir" "$t_mon"
  write_markers "$dir" label=fresh-install kind=fresh-install tree="$(tree_label "$REPO")" rc="$rc" \
    t_monitor_start="$t_mon" t_step_start="$t_start" t_step_end="$t_end" t_monitor_end="$(stamp)" \
    restarted="$(sed -n 's/.*restarting (changed): //p' "$log" | head -n1)" \
    error_line="$(grep -E ': ERROR: ' "$log" | tail -n1)" app_id_before=none \
    app_id_after="$(podman inspect --format '{{.Id}}' nextcloud-app 2>/dev/null || echo none)" \
    mac_before=none mac_after="$mac_after" assign_before=none assign_after="$(assign_type)"
  line=$(nw analyze "$dir" 2>&1) || line="analysis failed: $line"
  tail -n 30 "$log"
  info fresh-install 'measured' "$line"
  info fresh-install 'joins (s after install.sh started), bridge address changes after the app joined, outages after the first good answer' \
    "$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(json.dumps({k: r.get(k) for k in ("joins_s", "mac_changes_after_app_join", "mac_changes", "model_outage_expected", "would_move_unpinned", "after_up", "probes")}, indent=1))' "$a" 2>&1)"
  info fresh-install 'occ calls retried during the initial install' "$(grep -E 'succeeded at attempt|failed \(exit code' "$log" || echo 'none')"
  check fresh-install 'install.sh exited 0 at its first attempt (a fresh host: Nextcloud installs while it waits)' exit_is "$rc" 0
  check fresh-install 'its pin before the start found no network and did nothing (no pin line, no pin warning)' \
    pin_skipped_before_start "$log"
  check fresh-install 'it pinned the new bridge after the units started (the address the bridge has now)' \
    pin_after_start "$log" "$mac_after"
  check fresh-install "the gateway's ExecStartPre pinned the bridge at the gateway's very first start" \
    gateway_pinned_since "$t_start" "$mac_after"
  check fresh-install "app_wait_ready waited through Nextcloud's initial install" \
    log_has "$log" 'waiting for the app to answer status\.php and occ status'
  check fresh-install '... until status.php and occ status answered twice in a row' \
    log_has "$log" 'install\.sh: status\.php: version .*occ status runs \(two checks in a row'
  check fresh-install 'configure-office.sh installed and configured richdocuments on the new instance' \
    log_has "$log" 'configure-office\.sh: Office is configured for'
  check fresh-install 'no occ call or step failed for good (no final occ failure, no ERROR line)' \
    lacks_line "$log" 'failed [0-9]+ time\(s\) within|: ERROR: '
  check fresh-install 'the smoke test passed' log_has "$log" 'is installed and healthy'
  check fresh-install 'the bridge is pinned (addr_assign_type 3)' bash -c "grep -x 'bridge addr_assign_type 3' '$dir/facts-after.txt'"
  check fresh-install 'data: the bridge was watched from its creation' field_at_least "$a" "r['probes']['bridge_rows']" 1
  check fresh-install "data: the app's neighbour entry and name lookups were watched" field_at_least "$a" "r['probes']['dns_app']" 1
  check fresh-install 'data: status.php was probed' field_at_least "$a" "r['probes']['status']" 1
  gate fresh-install
}

phase_fullstart() { # phase_fullstart <count>: stop the whole stack (the bridge and the rootless network namespace go with
  # the last container), start it again as at boot, and watch the new bridge and the app from the moment they exist
  local i d rc t_mon t_start t_up mac_after line a
  for i in $(seq 1 "$1"); do
    d=$RES/fullstart/start-$i
    mkdir -p "$d"
    say "full start $i: stop nextcloud.target, then start it again"
    settle "$d/settle-before.log" || true
    if ! { systemctl --user stop nextcloud-cron.timer nextcloud.target && no_containers; } >"$d/stop.log" 2>&1; then
      check "fullstart-$i" 'the whole stack stopped' bash -c "cat '$d/stop.log'; false"
      continue
    fi
    t_mon=$(stamp)
    NS_PID='' APP_PID='' start_monitors "$d"
    late_watch "$d" &
    MON_PIDS+=($!)
    t_start=$(stamp)
    if systemctl --user start nextcloud.target nextcloud-cron.timer >"$d/start.log" 2>&1; then rc=0; else rc=$?; fi
    t_up=''
    if settle "$d/settle.log"; then t_up=$(stamp); fi # settle idles 45 s once the stack answers
    stop_monitors "$d"
    facts "$d" after
    mac_after=$(bridge_mac)
    collect_logs "$d" "$t_mon"
    write_markers "$d" label="fullstart-$i" kind=fullstart action='systemctl --user start nextcloud.target' rc="$rc" \
      t_monitor_start="$t_mon" t_step_start="$t_start" t_step_end="${t_up:-$t_start}" t_monitor_end="$(stamp)" \
      mac_before=none mac_after="$mac_after" assign_before=none assign_after="$(assign_type)"
    line=$(nw analyze "$d" 2>&1) || line="analysis failed: $line"
    a=$d/analysis.json
    info "fullstart-$i" 'measured' "$line"
    info "fullstart-$i" 'joins (s after the start), bridge address changes after the app joined, outages after the first good answer' \
      "$(python3 -I -c 'import json, sys; r = json.load(open(sys.argv[1])); print(json.dumps({k: r.get(k) for k in ("joins_s", "mac_changes_after_app_join", "mac_changes", "model_outage_expected", "would_move_unpinned", "after_up", "probes")}, indent=1))' "$a" 2>&1)"
    check "fullstart-$i" 'the stack started and answered status.php, occ status and Collabora discovery' \
      bash -c "test $rc = 0 && test -n '$t_up' || { tail -n 5 '$d/settle.log'; cat '$d/start.log'; false; }"
    check "fullstart-$i" 'the new bridge is pinned (addr_assign_type 3)' bash -c "grep -x 'bridge addr_assign_type 3' '$d/facts-after.txt'"
    check "fullstart-$i" "the gateway's ExecStartPre pinned it at the gateway's start (the address the bridge has now)" \
      gateway_pinned_since "$t_start" "$mac_after"
    check "fullstart-$i" 'data: the bridge was watched from its creation' field_at_least "$a" "r['probes']['bridge_rows']" 1
    check "fullstart-$i" "data: the app's name lookups were watched" field_at_least "$a" "r['probes']['dns_app']" 1
  done
  gate fullstart
}

sample() { # sample <kind> <n>
  local kind=$1 n=$2 dir tree rc t_mon t_start t_end t_monend app_before mac_before as_before cached label
  label=$kind-$n
  dir=$RES/samples/$label
  mkdir -p "$dir"
  case $kind in
    before | pinned-before) tree=$T284 ;;
    after | after-over-284266a) tree=$REPO ;;
    fresh-restart) if ((n % 2)); then tree=$TMOD; else tree=$REPO; fi ;;
    *) echo "unknown sample kind $kind" >&2; return 2 ;;
  esac
  if [[ $kind == fresh-restart ]]; then
    # No reset: the bridge is the one the fresh install of this checkout created (base-checkout), and every sample
    # flips the comment in the office and gateway units, so install.sh restarts exactly those two.
    say "sample $label: install.sh of $(tree_label "$tree") over the fresh install of this checkout (restarts nextcloud-office and nextcloud-gateway)"
    if ! settle "$dir/reset.log"; then
      info "sample-$label" 'the stack did not settle; sample not counted' "$(tail -n 20 "$dir/reset.log")"
      echo "$label" >>"$WORK/skipped-samples"
      return 0
    fi
  else
    if [[ $kind == after-over-284266a ]]; then
      say "sample $label: 284266a over 19a7609 (step 3 as it is), then install.sh of $(tree_label "$tree") over that"
    else
      say "sample $label: install.sh of $(tree_label "$tree") over 19a7609 (restarts nextcloud-office and nextcloud-gateway)"
    fi
    if ! reset_to_base "$dir"; then
      info "sample-$label" 'reset to 19a7609 failed; sample not counted' "$(tail -n 20 "$dir"/reset*.log)"
      echo "$label" >>"$WORK/skipped-samples"
      return 0
    fi
  fi
  if [[ $kind == after-over-284266a ]]; then
    # The device as step 3 leaves it today: 284266a's units applied and office and gateway restarted, its
    # install.sh finished or stopped silently by a stall. Either way this checkout's install.sh comes next.
    if (cd "$T284" && scripts/install.sh) >"$dir/pre-284266a.log" 2>&1; then rc=0; else rc=$?; fi
    echo "284266a install.sh over 19a7609: exit code $rc" >>"$dir/reset.log"
    info "sample-$label" "first 284266a over 19a7609: exit code $rc" "$(tail -n 4 "$dir/pre-284266a.log")"
    if ! settle "$dir/reset.log"; then
      info "sample-$label" 'the stack did not settle after 284266a; sample not counted' "$(tail -n 20 "$dir/reset.log")"
      echo "$label" >>"$WORK/skipped-samples"
      return 0
    fi
  fi
  facts "$dir" before
  if [[ $kind == pinned-before ]]; then
    (cd "$REPO" && bash -c 'set -euo pipefail; REPO=$PWD; . scripts/lib/quadlet-lib.sh; . scripts/app.sh; app_pin_bridge_mac; echo "pinned=$APP_BRIDGE_PINNED"') \
      >"$dir/pin.log" 2>&1 || true
    facts "$dir" before
  fi
  app_before=$(podman inspect --format '{{.Id}}' nextcloud-app 2>/dev/null || echo none)
  mac_before=$(bridge_mac)
  as_before=$(assign_type)
  cached=$(app_cached_gw)
  (cd "$tree" && scripts/install.sh --dry-run) >"$dir/dryrun.log" 2>&1 || true
  t_mon=$(stamp)
  start_monitors "$dir"
  sleep 10
  t_start=$(stamp)
  if (cd "$tree" && scripts/install.sh) >"$dir/install.log" 2>&1; then rc=0; else rc=$?; fi
  t_end=$(stamp)
  sleep 60
  t_monend=$(stamp)
  stop_monitors "$dir"
  facts "$dir" after
  collect_logs "$dir" "$t_mon"
  write_markers "$dir" label="$label" kind="$kind" tree="$(tree_label "$tree")" rc="$rc" \
    t_monitor_start="$t_mon" t_step_start="$t_start" t_step_end="$t_end" t_monitor_end="$t_monend" \
    restarted="$(sed -n 's/.*restarting (changed): //p' "$dir/install.log" | head -n1)" \
    error_line="$(grep -E ': ERROR: ' "$dir/install.log" | tail -n1)" \
    app_id_before="$app_before" app_id_after="$(podman inspect --format '{{.Id}}' nextcloud-app 2>/dev/null || echo none)" \
    mac_before="$mac_before" mac_after="$(bridge_mac)" assign_before="$as_before" assign_after="$(assign_type)" \
    cached_before="$cached"
  local line a=$dir/analysis.json
  line=$(nw analyze "$dir" 2>&1) || line="analysis failed: $line"
  echo "$line"
  info "sample-$label" 'measured' "$line"$'\n'"install.sh, last lines:"$'\n'"$(tail -n 6 "$dir/install.log")"
  SAMPLES_MEASURED=$((SAMPLES_MEASURED + 1))
  # Data guards: no bridge rows would make "the bridge kept its MAC address" pass on nothing (the netns monitor did
  # not start), no probes a downtime of 0 s. The restarts change the bridge's ports, so at least 2 rows.
  check "sample-$label" 'data: the bridge was watched (at least 2 rows: the restarts change its ports)' \
    field_at_least "$a" "r['probes']['bridge_rows']" 2
  check "sample-$label" 'data: status.php was probed' field_at_least "$a" "r['probes']['status']" 1
  case $kind in
    after)
      check "sample-$label" 'install.sh exited 0' exit_is "$rc" 0
      check "sample-$label" 'restarted nextcloud-office and nextcloud-gateway, as the update path does' \
        field_is "$a" "r['restarted']" 'nextcloud-office.service nextcloud-gateway.service'
      check "sample-$label" 'the app container was not restarted' field_is "$a" "r['app_restarted']" False
      check "sample-$label" 'install.sh pinned the bridge before the restarts' pin_before_restart "$dir/install.log"
      check "sample-$label" 'the bridge kept its MAC address' field_is "$a" "len(r['mac_changes'])" 0
      check "sample-$label" 'status.php down at most 60 s (update path bound)' field_at_most "$a" "r['status']['max_s']" 60
      ;;
    after-over-284266a)
      check "sample-$label" 'install.sh exited 0' exit_is "$rc" 0
      check "sample-$label" 'restarted nextcloud-gateway only (the one unit this checkout changes against 284266a)' \
        field_is "$a" "r['restarted']" 'nextcloud-gateway.service'
      check "sample-$label" 'the app container was not restarted' field_is "$a" "r['app_restarted']" False
      check "sample-$label" 'install.sh pinned the bridge before the restart' pin_before_restart "$dir/install.log"
      check "sample-$label" 'the bridge kept its MAC address' field_is "$a" "len(r['mac_changes'])" 0
      check "sample-$label" 'status.php down at most 60 s (update path bound)' field_at_most "$a" "r['status']['max_s']" 60
      ;;
    pinned-before)
      check "sample-$label" 'control: the bridge kept its MAC address' field_is "$a" "len(r['mac_changes'])" 0
      check "sample-$label" 'control: 284266a install.sh exited 0 on the pinned bridge' exit_is "$rc" 0
      ;;
    fresh-restart)
      check "sample-$label" 'install.sh exited 0' exit_is "$rc" 0
      check "sample-$label" 'restarted nextcloud-office and nextcloud-gateway (their units changed), as the update path does' \
        field_is "$a" "r['restarted']" 'nextcloud-office.service nextcloud-gateway.service'
      check "sample-$label" 'the app container was not restarted' field_is "$a" "r['app_restarted']" False
      check "sample-$label" 'install.sh pinned the bridge before the restarts' pin_before_restart "$dir/install.log"
      check "sample-$label" 'the bridge kept its MAC address' field_is "$a" "len(r['mac_changes'])" 0
      check "sample-$label" "the gateway's ExecStartPre pinned the same address when it started again" \
        gateway_pinned_since "$t_start" "$mac_before"
      check "sample-$label" 'status.php down at most 60 s (update path bound)' field_at_most "$a" "r['status']['max_s']" 60
      ;;
  esac
}

phase_samples() { # phase_samples <kind> <count>: the phase fails unless every sample was measured
  local i
  [[ $1 != fresh-restart ]] || make_tmod
  SAMPLES_MEASURED=0
  for i in $(seq 1 "$2"); do sample "$1" "$i"; done
  check "samples-$1" "all $2 samples were measured (a sample whose reset or settle failed is not)" \
    bash -c "echo 'measured: $SAMPLES_MEASURED of $2'; test $SAMPLES_MEASURED -eq $2"
  gate "samples-$1"
}

phase_mechanism() { # phase_mechanism <count>
  local i dir unit expect cached owner rc t_mon t_start t_end t_monend line
  dir=$RES/mechanism
  mkdir -p "$dir"
  say 'mechanism: a new unpinned bridge, then one restart at a time'
  if [[ ! -e $WORK/base-fresh ]]; then
    if ! reset_to_base "$dir"; then
      check mechanism 'the stack was reset to 19a7609 on a new bridge' bash -c "tail -n 20 '$dir'/reset*.log; false"
      gate mechanism
    fi
  else
    rm -f "$WORK/base-fresh"
    settle "$dir/reset.log" || true
  fi
  for i in $(seq 1 "$1"); do
    local d=$dir/action-$i
    mkdir -p "$d"
    facts "$d" before
    read -r cached _ <<<"$(app_cached_gw)"
    owner=$(port_owner "$cached" "$d/ifmap-before.txt")
    case $owner in
      nextcloud-gateway) unit=nextcloud-gateway.service expect=yes ;;
      nextcloud-office) unit=nextcloud-office.service expect=yes ;; # restarts the gateway too (Requires=)
      *) unit=nextcloud-gateway.service expect=no ;;
    esac
    # expect: the owner-leaves heuristic (an outage if the port with the app's cached address leaves). It misses a
    # lower address joining (2 of 12 in run 52176430902); the analysis applies the corrected model afterwards.
    say "mechanism $i: the app caches $cached for the bridge address (port of $owner); restarting $unit; owner-leaves heuristic: $expect"
    t_mon=$(stamp)
    start_monitors "$d"
    sleep 5
    t_start=$(stamp)
    if systemctl --user restart "$unit"; then rc=0; else rc=$?; fi
    t_end=$(stamp)
    sleep 75
    t_monend=$(stamp)
    stop_monitors "$d"
    facts "$d" after
    collect_logs "$d" "$t_mon"
    write_markers "$d" label="mechanism-$i" kind=mechanism action="restart $unit" rc="$rc" expect_outage="$expect" \
      cached_before="$cached" cached_owner="$owner" t_monitor_start="$t_mon" t_step_start="$t_start" \
      t_step_end="$t_end" t_monitor_end="$t_monend" mac_before="none" mac_after="$(bridge_mac)"
    line=$(nw analyze "$d" 2>&1) || line="analysis failed: $line"
    info "mechanism-$i" "restart $unit with the app caching the MAC of $owner's port; owner-leaves heuristic: $expect" "$line"
    settle "$d/settle.log" || true
  done
}

phase_macopt() {
  local out rc
  if out=$(podman network create --opt mac=02:00:00:00:00:01 ci-mac-opt-test 2>&1); then rc=0; else rc=$?; fi
  info macopt 'podman network create --opt mac=... (a MAC address in the network definition)' "exit code $rc: $out"
  podman network rm -f ci-mac-opt-test >/dev/null 2>&1 || true
  info macopt 'podman network create --help: --opt' "$(podman network create --help 2>&1 | grep -A6 -- '--opt' | head -n 12)"
}

app_fn() { # app_fn <shell code>: scripts/app.sh of this checkout, sourced, then the code
  (cd "$REPO" && bash -c 'set -euo pipefail; REPO=$PWD; . scripts/lib/quadlet-lib.sh; . scripts/app.sh; ql_env_load "$ENV_FILE"; eval "$1"' _ "$1")
}
stale_gateway() { # what a bridge MAC change leaves in the app: its entry for the bridge address points nowhere
  # Permanent, so that an ARP request from the bridge (which carries the real address) cannot heal it early: in run
  # 52176430902 a reachable entry like this was overridden after 3.3 s. heal_gateway removes it.
  in_app ip neigh replace "$GW" lladdr "$STALE_MAC" dev eth0 nud permanent
  in_app ip -4 neigh show "$GW"
}
heal_gateway() { # the entry goes; the next packet resolves the bridge address again
  in_app ip neigh del "$GW" dev eth0 2>/dev/null || true
  printf '%s healed: ' "$(stamp)"
  in_app ip -4 neigh show "$GW" | tr '\n' ' '
  echo
}
heal_after() { # heal_after <seconds> <log>: heal_gateway in the background; HEAL_PID
  (
    sleep "$1"
    heal_gateway >>"$2" 2>&1
  ) &
  HEAL_PID=$!
}

phase_negative() {
  local dir=$RES/negative rc t_mon t_start started
  mkdir -p "$dir"
  facts "$dir" before
  [[ -n $APP_PID && -n $GW ]] || { check negative 'the app and the bridge address are known' false; gate negative; }
  trap 'heal_gateway >>"$RES/negative/heal.log" 2>&1 || true' EXIT
  t_mon=$(stamp)
  start_monitors "$dir"
  t_start=$(stamp)
  say 'negative 1: the app cannot reach the bridge address; app_occ_retry with a 5 s bound must fail and print what occ printed'
  stale_gateway | tee "$dir/stale-1.txt" || true
  started=$SECONDS
  if app_fn 'app_occ_retry 5 background:cron >/dev/null' >"$dir/short.out" 2>"$dir/short.err"; then rc=0; else rc=$?; fi
  echo "app_occ_retry 5 returned $rc after $((SECONDS - started)) s" | tee -a "$dir/short.err.info"
  heal_gateway | tee -a "$dir/heal.log"
  cat "$dir/short.err"
  check negative 'app_occ_retry 5 fails during the stall' exit_is "$rc" nonzero
  check negative 'it says which occ call failed' log_has "$dir/short.err" 'WARNING: occ background:cron failed'
  check negative "it shows occ's own error (occ prints it on its standard output)" log_has "$dir/short.err" \
    'unhandled exception|name resolution|could not translate|Failed to connect|SQLSTATE'
  check negative 'nothing reached the caller on standard output (it was sent to /dev/null in install.sh)' bash -c \
    "wc -c <'$dir/short.out'; test ! -s '$dir/short.out'"
  sleep 20
  say 'negative 2: the same for 45 s; app_occ_retry with the default bound rides it out'
  stale_gateway | tee "$dir/stale-2.txt" || true
  heal_after 45 "$dir/heal.log"
  started=$SECONDS
  # shellcheck disable=SC2016 # expanded by app_fn's shell
  if app_fn 'app_occ_retry "$OCC_RETRY_S" background:cron >/dev/null' >"$dir/default.out" 2>"$dir/default.err"; then rc=0; else rc=$?; fi
  echo "app_occ_retry (default bound) returned $rc after $((SECONDS - started)) s" | tee -a "$dir/default.err.info"
  wait "$HEAL_PID" || true
  cat "$dir/default.err"
  check negative 'app_occ_retry (default bound) succeeds once the stall is over' exit_is "$rc" 0
  check negative 'it retried through the 45 s stall' log_has "$dir/default.err" 'succeeded at attempt ([2-9]|[1-9][0-9])'
  sleep 20
  say 'negative 3: the same for 60 s; install.sh of this checkout (nothing to restart) waits and finishes'
  stale_gateway | tee "$dir/stale-3.txt" || true
  heal_after 60 "$dir/heal.log"
  started=$SECONDS
  if (cd "$REPO" && scripts/install.sh) >"$dir/install.log" 2>&1; then rc=0; else rc=$?; fi
  echo "install.sh returned $rc after $((SECONDS - started)) s" | tee -a "$dir/install.info"
  wait "$HEAL_PID" || true
  tail -n 25 "$dir/install.log"
  check negative 'install.sh exited 0 through the 60 s stall' exit_is "$rc" 0
  check negative 'it waited for the app' log_has "$dir/install.log" 'waiting for the app to answer'
  sleep 20
  stop_monitors "$dir"
  collect_logs "$dir" "$t_mon"
  write_markers "$dir" label=negative kind=negative rc="$rc" t_monitor_start="$t_mon" t_step_start="$t_start" \
    t_step_end="$(stamp)" t_monitor_end="$(stamp)"
  info negative 'measured' "$(nw analyze "$dir" 2>&1 || true)"
  gate negative
}

inject_after_line() { # inject_after_line <log> <regex> <timeout s> <record>: stale_gateway as soon as the line appears
  local deadline=$((SECONDS + $3))
  while ((SECONDS < deadline)); do
    if grep -qE -- "$2" "$1" 2>/dev/null; then
      {
        printf '%s line seen: ' "$(stamp)"
        grep -E -- "$2" "$1" | head -n 1
        stale_gateway
        printf '%s stale entry set\n' "$(stamp)"
      } >>"$4" 2>&1
      return 0
    fi
    sleep 0.02
  done
  echo "line not seen within $3 s: $2" >>"$4"
  return 1
}
silent_case() { # silent_case <name> <tree> <line regex> <heal after s|exit> [VAR=value...]
  # install.sh of <tree>; the moment it logs <line> (its wait for the app is over), the app loses the bridge
  # address, as after a bridge MAC change. The stall lasts until install.sh exits, or <heal after> seconds.
  # Up to 3 attempts: an occ call that resolved its names before the stall began does not see it.
  local name=$1 tree=$2 re=$3 heal=$4 dir=$RES/negative/$1 n log rc pid hit
  shift 4
  mkdir -p "$dir"
  for n in 1 2 3; do
    log=$dir/install-$n.log
    (cd "$tree" && env "$@" scripts/install.sh) >"$log" 2>&1 &
    pid=$!
    HEAL_PID=''
    if inject_after_line "$log" "$re" 900 "$dir/inject-$n.txt" && [[ $heal != exit ]]; then
      heal_after "$heal" "$dir/inject-$n.txt"
    fi
    if wait "$pid"; then rc=0; else rc=$?; fi
    [[ -z $HEAL_PID ]] || wait "$HEAL_PID" || true
    heal_gateway >>"$dir/inject-$n.txt" 2>&1
    hit=0
    grep -qE 'failed \(exit code|: ERROR: ' "$log" && hit=1
    ((rc == 0)) || hit=1
    echo "attempt $n: exit code $rc, stall seen by install.sh: $hit" | tee -a "$dir/attempts.txt"
    SILENT_RC=$rc SILENT_LOG=$log
    ((hit == 0)) || break
    settle "$dir/settle-$n.log" || true
  done
}
last_line_is() { # last_line_is <log> <regex>
  printf 'last line: %s\n' "$(tail -n 1 "$1")"
  tail -n 1 "$1" | grep -qE -- "$2"
}
lacks_line() { # lacks_line <log> <regex>
  if grep -E -- "$2" "$1"; then return 1; fi
  printf 'no line matches %s\n' "$2"
}

phase_silent() {
  local dir=$RES/negative
  mkdir -p "$dir"
  facts "$dir" silent-before
  [[ -n $APP_PID && -n $GW ]] || { check silent 'the app and the bridge address are known' false; gate silent; }
  trap 'heal_gateway >>"$RES/negative/heal.log" 2>&1 || true' EXIT
  say 'silent A: 284266a install.sh; the app loses the bridge address right after its single status.php check'
  silent_case silent-a-284266a "$T284" 'install.sh: status\.php: version' exit
  tail -n 5 "$SILENT_LOG"
  if [[ $SILENT_RC == 0 ]]; then
    info silent '284266a: not reproduced (in 3 attempts the occ call resolved its names before the stall began)' \
      "$(cat "$RES/negative/silent-a-284266a/attempts.txt")"
  else
    check silent '284266a: install.sh exits non-zero during the stall' exit_is "$SILENT_RC" nonzero
    check silent '284266a: ... and says nothing about it (the defect)' lacks_line "$SILENT_LOG" ': ERROR: |WARNING: occ'
    check silent '284266a: its last line is the status.php check' last_line_is "$SILENT_LOG" 'status\.php: version'
  fi
  settle "$dir/settle-a.log" || true
  say 'silent C: this checkout with NEXTCLOUD_OCC_RETRY_S=5; the same stall right after its wait for the app'
  silent_case silent-c-bound5 "$REPO" 'install.sh: status\.php: .*occ status runs' exit NEXTCLOUD_OCC_RETRY_S=5
  tail -n 25 "$SILENT_LOG"
  check silent 'this checkout, 5 s bound: install.sh exits non-zero during the stall' exit_is "$SILENT_RC" nonzero
  check silent '... and says which occ call failed' log_has "$SILENT_LOG" 'ERROR: occ background:cron failed \(what it printed is above\)'
  check silent "... and shows occ's own error" log_has "$SILENT_LOG" 'unhandled exception|name resolution|could not translate|Failed to connect|SQLSTATE'
  settle "$dir/settle-c.log" || true
  say 'silent B: this checkout, default bound; the same stall for 45 s right after its wait for the app'
  silent_case silent-b-default "$REPO" 'install.sh: status\.php: .*occ status runs' 45
  tail -n 25 "$SILENT_LOG"
  check silent 'this checkout: install.sh exits 0 through the 45 s stall' exit_is "$SILENT_RC" 0
  check silent '... after retrying the occ call' log_has "$SILENT_LOG" 'occ background:cron succeeded at attempt ([2-9]|[1-9][0-9])'
  gate silent
}

lifecycle_step() { # lifecycle_step <name> <same|new> <command...>
  # same: the bridge lives on (the step stops no more than some containers); its address must not change.
  # new: the step stops the whole stack, so the bridge and the rootless network namespace are new ones afterwards;
  # the gateway's ExecStartPre must have pinned the new bridge during the step (its journal line names the address).
  local name=$1 bridge=$2 dir=$RES/lifecycle/$1 rc t_mon mac_before ns_before mac_after
  shift 2
  mkdir -p "$dir"
  say "lifecycle: $name"
  facts "$dir" before
  mac_before=$(bridge_mac) ns_before=$(netns_id)
  t_mon=$(stamp)
  NS_PID='' APP_PID='' start_monitors "$dir" # host-side monitors only: a cold stop replaces the namespaces
  if (cd "$REPO" && "$@") >"$dir/run.log" 2>&1; then rc=0; else rc=$?; fi
  sleep 10
  stop_monitors "$dir"
  facts "$dir" after
  mac_after=$(bridge_mac)
  collect_logs "$dir" "$t_mon"
  tail -n 12 "$dir/run.log"
  info "lifecycle-$name" 'the bridge before and after' \
    "MAC $mac_before -> $mac_after; rootless network namespace $ns_before -> $(netns_id)"
  check "lifecycle-$name" "$* exited 0" exit_is "$rc" 0
  check "lifecycle-$name" 'the bridge is pinned afterwards (addr_assign_type 3)' bash -c "grep -x 'bridge addr_assign_type 3' '$dir/facts-after.txt'"
  if [[ $bridge == same ]]; then
    check "lifecycle-$name" 'the bridge kept its MAC address (before and after the step)' same_mac "$mac_before" "$mac_after"
  else
    check "lifecycle-$name" "the gateway's ExecStartPre pinned the new bridge during the step (it names the address the bridge has now)" \
      gateway_pinned_since "$t_mon" "$mac_after"
  fi
}

phase_lifecycle() {
  local cold
  lifecycle_step backup same scripts/backup.sh
  lifecycle_step backup-cold new scripts/backup.sh --cold --no-data
  cold=$(tail -n 1 "$RES/lifecycle/backup-cold/run.log")
  if [[ -d $cold ]]; then
    lifecycle_step restore same scripts/restore.sh "$cold" --with-html --yes # the app and gateway restart, office stays
  else
    check lifecycle-restore 'a cold backup directory to restore' bash -c "echo 'no backup directory: $cold'; false"
  fi
  lifecycle_step upgrade new scripts/upgrade.sh --yes # its cold backup stops the stack
  gate lifecycle
}

phase_final() {
  mkdir -p "$RES"
  pkill -f '[n]etwatch.py' 2>/dev/null || true
  sudo pkill -f '[n]etwatch.py' 2>/dev/null || true
  sudo chown -R "$(id -u):$(id -g)" "$RES" 2>/dev/null || true
  {
    podman ps -a --format '{{.Names}} {{.Image}} {{.Status}}'
    echo
    systemctl --user list-units 'nextcloud*' --all --no-pager
    echo
    podman network inspect nextcloud-network
  } >"$RES/state.txt" 2>&1 || true
  journalctl --user -o short-iso-precise --no-pager >"$RES/journal-user-all.txt" 2>&1 || true
  # shellcheck disable=SC2024
  sudo journalctl -k -o short-iso-precise --no-pager >"$RES/journal-kernel-all.txt" 2>&1 || true
  [[ ! -f $WORK/skipped-samples ]] || cp "$WORK/skipped-samples" "$RES/skipped-samples.txt"
  nw aggregate "$RES" || true
  say 'scrub: the generated passwords out of every result file'
  python3 -I - "$RES" "$PRIV" <<'PY'
import os, sys
res, priv = sys.argv[1:3]
values = []
if os.path.isdir(priv):
    for name in os.listdir(priv):
        with open(os.path.join(priv, name)) as handle:
            value = handle.read().strip()
        if len(value) >= 8:
            values.append(value)
changed = left = 0
for root, _, files in os.walk(res):
    for name in files:
        path = os.path.join(root, name)
        with open(path, encoding='utf-8', errors='surrogateescape') as handle:
            text = handle.read()
        new = text
        for value in values:
            new = new.replace(value, '***')
        if new != text:
            with open(path, 'w', encoding='utf-8', errors='surrogateescape') as handle:
                handle.write(new)
            changed += 1
        if any(value in new for value in values):
            left += 1
print(f'{len(values)} generated password(s); {changed} file(s) changed; {left} file(s) still holding one')
sys.exit(1 if left else 0)
PY
  python3 -I - "$RES" <<'PY'
import json, os, sys
res = sys.argv[1]
rows = []
path = os.path.join(res, 'checks.jsonl')
if os.path.exists(path):
    rows = [json.loads(line) for line in open(path)]
counts = {k: sum(1 for r in rows if r['result'] == k) for k in ('pass', 'fail', 'info')}
lines = [f"**{counts['pass']} passed, {counts['fail']} failed, {counts['info']} info**", '',
         '| phase | check | result |', '|---|---|---|']
lines += [f"| {r['phase']} | {r['name']} | {r['result']} |" for r in rows]
with open(os.path.join(res, 'summary.md'), 'w') as out:
    out.write('\n'.join(lines) + '\n')
with open(os.path.join(res, 'summary.json'), 'w') as out:
    json.dump({'counts': counts, 'failed': [r['phase'] + ': ' + r['name'] for r in rows if r['result'] == 'fail']},
              out, indent=1)
print('\n'.join(lines))
step_summary = os.environ.get('GITHUB_STEP_SUMMARY')
if step_summary:
    with open(step_summary, 'a') as out:
        out.write('\n'.join(lines) + '\n')
PY
}

phase=${1:?'usage: run.sh <phase> [args]'}
shift
mkdir -p "$RES"
case $phase in
  prep) phase_prep ;;
  userenv) phase_userenv ;;
  images) phase_images ;;
  trees) phase_trees ;;
  base) phase_base ;;
  base-checkout) phase_base_checkout ;;
  samples) phase_samples "$@" ;;
  mechanism) phase_mechanism "$@" ;;
  macopt) phase_macopt ;;
  fullstart) phase_fullstart "$@" ;;
  negative) phase_negative ;;
  silent) phase_silent ;;
  lifecycle) phase_lifecycle ;;
  final) phase_final ;;
  *) echo "unknown phase $phase" >&2; exit 2 ;;
esac
