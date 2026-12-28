#!/usr/bin/env bash
# shellcheck disable=SC2317 # the check functions below run through check(), an indirect call
# .github/office-browser-e2e/run.sh: tests/office_browser.py on fresh installs of this checkout, on a throwaway
# GitHub-hosted Ubuntu 24.04 runner: rootless Podman 4.9.3 + Quadlet under systemd --user with linger.
#
# CI ONLY. It changes the machine it runs on (apt, sudo, a dummy network interface, linger, systemd --user, podman
# images and secrets, a fault in the gateway) and refuses to run anywhere but on a GitHub-hosted runner.
#
#   run.sh <phase> [label]
#
# Phases, in the order of .github/workflows/office-browser-e2e.yml:
#   prep userenv images install playwright   a fresh install of this checkout with scripts/install.sh
#   office <label>          tests/office_browser.py; must pass
#   restart                 nextcloud.target stopped (every container gone) and started again; smoke test
#   original <label>        the test as it was at 284266a, for the record (expected to fail; not a gate)
#   negative-save <label>   the gateway refuses WOPI PutFile: the test must fail at its save check
#   negative-edit <label>   richdocuments lets only an empty group edit, the test runs as a user who is no
#                           admin: it must fail at its edit check, after the document loaded
#   welcome escape          the welcome overlay's click event is lost (page_fault.py): the test, as a new user who
#                           sees the overlay, must close it with Escape and pass
#   welcome stuck           its click event and Escape are both lost: the test must fail at its overlay check
#   final                   images, unit states, logs, scrub (generated passwords, WOPI and settings tokens), summary
#   scrub-selftest          redact() and the scrub on generated sample lines (the lint job; no machine change)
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
# A documentation-range address on a dummy interface stands in for a LAN address. The public URL uses it, so the
# Collabora container can call Nextcloud back through the gateway (127.0.0.1 would be its own loopback).
LAN_IP=192.0.2.10
PUBLIC_URL=http://$LAN_IP:18081
LOCAL_URL=http://127.0.0.1:18081
# maint/image-v1 before this branch: its tests/office_browser.py is the one from 19a7609.
ORIGINAL_COMMIT=284266aa33c1e56ba569f82ee1e0e83afcee1c22
CONTAINERS=(nextcloud-db nextcloud-redis nextcloud-app nextcloud-office nextcloud-gateway)
# The public images of the units in quadlet/, by the digests that the first device image's release lock
# (2026.12.27-rc1) records for these tags: <container> <reference by digest> <image ID> <tag in quadlet/>.
# nextcloud-app is built from Containerfile (its base is pinned by digest there).
PINNED_IMAGES=(
  'nextcloud-db docker.io/pgvector/pgvector@sha256:eac621400b7b7ff52493883e41e930e3d104695fea5b68cc0c42370cf7880067 9b05db12a35460fff0587e009f9326e414a53e9484555547f96d214a2ba98ef7 docker.io/pgvector/pgvector:0.8.6-pg16'
  'nextcloud-redis docker.io/library/redis@sha256:de4d18872bf67ad0bd62224a712263975ca1d53b9b1d0d5d076082e7fa887890 d1e21a26915a35a6eb5d820018cd55adfcda02e02f7d629e1f42df397d5494ad docker.io/library/redis:8.10.1-alpine'
  'nextcloud-office docker.io/collabora/code@sha256:b1845bd69719363b8cb9e93c71b1b22baaceacb45bcdd83b130e31ee6edaf6f0 a35ff1de149aeae0b1c9ecc83ab9406bd14a788cd61284e95b88b602df4a6ba3 docker.io/collabora/code:26.04.4.2.1'
  'nextcloud-gateway docker.io/nginxinc/nginx-unprivileged@sha256:f7d0d0f2ebc0486dc110278672b9073f7fd641e58376b112b0c8865cf36d2e36 696695300a3c18a324c07ecb41f220e8c470302148b0378770cf5c70e6458ea0 docker.io/nginxinc/nginx-unprivileged:1.29.3-alpine'
)
SUCCESS_LINE='Collabora opened, edited, and saved ODT through WOPI'
FAILED=0

say() { printf '\n=== %s\n' "$*"; }
# Tokens in access log lines and test output, short-lived and throwaway but redacted all the same: Nextcloud's WOPI
# access tokens (access_token= in URLs, "access_token": in JSON) and the richdocuments settings token in the paths of
# the settings files Collabora fetches (/apps/richdocuments/settings/userconfig/<token>/..., also URL-encoded once
# or twice).
# redact() filters what the job log shows; scrub_results applies the same patterns to every result file.
redact() {
  sed -E -e 's/(access_token(_ttl)?=)[^&" ]+/\1<redacted>/g' \
    -e 's/("access_token"[[:space:]]*:[[:space:]]*")[^"]+/\1<redacted>/g' \
    -e 's#(richdocuments(/|%2[Ff]|%252[Ff])settings(/|%2[Ff]|%252[Ff])[A-Za-z]+config(/|%2[Ff]|%252[Ff]))[^/%?&" ]+#\1<redacted>#g'
}
record() { # record <phase> <name> <pass|fail|info> <detail>
  python3 -I - "$RES/checks.jsonl" "$@" <<'PY'
import json, sys, time
path, phase, name, result, detail = sys.argv[1:6]
with open(path, 'a') as out:
    out.write(json.dumps({'time': time.strftime('%H:%M:%S'), 'phase': phase, 'name': name, 'result': result,
                          'detail': detail[-4000:]}) + '\n')
PY
}
check() { # check <phase> <name> <command...>: a must-pass check; the command's output is its detail
  local phase=$1 name=$2 out rc result
  shift 2
  if out=$("$@" 2>&1); then rc=0; else rc=$?; fi
  if ((rc == 0)); then result=pass; else result=fail; FAILED=1; fi
  out=$(printf '%s\n' "$out" | redact)
  printf '[%s] %s: %s\n' "$result" "$phase" "$name"
  printf '%s\n' "$out" | tail -n 30 | sed 's/^/    /'
  record "$phase" "$name" "$result" "$out"
}
info() { # info <phase> <name> <detail>
  local out
  out=$(printf '%s\n' "$3" | redact)
  printf '[info] %s: %s\n' "$1" "$2"
  printf '%s\n' "$out" | tail -n 30 | sed 's/^/    /'
  record "$1" "$2" info "$out"
}
gate() {
  if ((FAILED)); then
    echo "phase $1: a must-pass check failed" >&2
    exit 1
  fi
}
occ() { podman exec -u www-data nextcloud-app php occ "$@"; }

# ---- small check functions (each prints what it compared) -----------------------------------------------------
wait_http() { # wait_http <url> <code> <seconds>
  local deadline=$((SECONDS + $3)) code=''
  while ((SECONDS < deadline)); do
    code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' "$1" || true)
    if [[ $code == "$2" ]]; then
      printf '%s answered %s\n' "$1" "$code"
      return 0
    fi
    sleep 3
  done
  printf '%s answered %s within %s s (want %s)\n' "$1" "${code:-nothing}" "$3" "$2"
  return 1
}
wait_discovery() { # wait_discovery <seconds>: Collabora's discovery through the gateway on the public URL
  local deadline=$((SECONDS + $1)) body
  while ((SECONDS < deadline)); do
    body=$(curl -fsS -m 10 "$PUBLIC_URL/hosting/discovery" 2>/dev/null || true)
    if [[ $body == *'<wopi-discovery'* ]]; then
      echo "discovery served on $PUBLIC_URL"
      return 0
    fi
    sleep 3
  done
  echo "no discovery on $PUBLIC_URL within $1 s"
  return 1
}
log_has() { # log_has <file> <fixed string>
  if grep -qF -- "$2" "$1"; then
    grep -F -- "$2" "$1" | tail -n 2
    return 0
  fi
  printf 'not in %s: %s\n' "${1##*/}" "$2"
  return 1
}
log_lacks() { # log_lacks <file> <fixed string>
  if grep -qF -- "$2" "$1"; then
    printf 'found in %s: %s\n' "${1##*/}" "$2"
    return 1
  fi
  printf 'absent from %s: %s\n' "${1##*/}" "$2"
}
exit_is() { # exit_is <rc> <want: 0 | nonzero>
  printf 'exit code %s (want %s)\n' "$1" "$2"
  if [[ $2 == 0 ]]; then [[ $1 == 0 ]]; else [[ $1 != 0 ]]; fi
}
container_ids() {
  local c
  for c in "${CONTAINERS[@]}"; do
    printf '%s %s\n' "$c" "$(podman inspect --format '{{.Id}}' "$c" 2>/dev/null || echo none)"
  done
}
# no_containers: every container of the stack gone within 180 s (Quadlet runs them with --rm). Only the answer of a
# podman ps that worked counts: when podman ps fails until the end, the check fails.
no_containers() {
  local deadline=$((SECONDS + 180)) names left state
  while :; do
    if names=$(podman ps -a --format '{{.Names}}' 2>&1); then
      left=$(printf '%s\n' "$names" | grep -xE 'nextcloud-(db|redis|app|office|gateway)' | paste -sd ' ' - || true)
      if [[ -z $left ]]; then
        echo 'podman ps -a lists no container of the stack'
        return 0
      fi
      state="still there: $left"
    else
      state="podman ps -a failed: $names"
    fi
    if ((SECONDS >= deadline)); then
      echo "after 180 s: $state"
      return 1
    fi
    sleep 2
  done
}
all_new_containers() { # all_new_containers <ids before>: every container runs again, each with a new ID
  local c before now bad=0
  for c in "${CONTAINERS[@]}"; do
    before=$(awk -v c="$c" '$1 == c { print $2 }' "$1")
    now=$(podman inspect --format '{{.Id}}' "$c" 2>/dev/null || echo none)
    printf '%s %s -> %s\n' "$c" "${before:0:12}" "${now:0:12}"
    [[ $now != none && $now != "$before" ]] || bad=1
  done
  return "$bad"
}
containers_run_pinned() {
  local line c id tag got bad=0
  for line in "${PINNED_IMAGES[@]}"; do
    read -r c _ id tag <<<"$line"
    got=$(podman inspect --format '{{.Image}}' "$c" 2>/dev/null || echo none)
    printf '%s runs %s (pinned %s, %s)\n' "$c" "${got:0:12}" "${id:0:12}" "$tag"
    [[ $got == "$id" ]] || bad=1
  done
  return "$bad"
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
# edit_groups_is <value>: richdocuments' edit_groups ('' = not set: everybody may edit), read from the app's
# configuration listing. A failing occ, or a listing without the richdocuments configuration, fails the check.
edit_groups_is() {
  local json got
  if ! json=$(occ config:list richdocuments --output=json); then
    echo 'occ config:list richdocuments failed'
    return 1
  fi
  got=$(python3 -I -c 'import json, sys
try:
    listing = json.load(sys.stdin)
except ValueError:
    sys.exit("occ config:list did not print JSON")
config = listing.get("apps", {}).get("richdocuments") if isinstance(listing, dict) else None
if not isinstance(config, dict) or "wopi_url" not in config:
    sys.exit("the listing holds no richdocuments configuration")
print(config.get("edit_groups", ""))' <<<"$json") || return 1
  printf "edit_groups '%s' (want '%s')\n" "$got" "$1"
  [[ $got == "$1" ]]
}
viewer_may_not_edit() { # ci-viewer's groups: neither admin nor ci-office-editors
  local groups
  groups=$(occ user:info ci-viewer --output=json 2>/dev/null |
    python3 -I -c 'import json, sys; print(" ".join(json.load(sys.stdin).get("groups", [])))') || return 1
  printf "ci-viewer groups: '%s'\n" "$groups"
  [[ " $groups " != *' admin '* && " $groups " != *' ci-office-editors '* ]]
}
user_gone() { # user_gone <uid>: occ user:list must work, list admin and not list <uid>
  local json
  if ! json=$(occ user:list --limit 0 --output=json); then
    echo 'occ user:list failed'
    return 1
  fi
  python3 -I -c 'import json, sys
uid = sys.argv[1]
try:
    users = json.load(sys.stdin)
except ValueError:
    sys.exit("occ user:list did not print JSON")
if not isinstance(users, dict) or "admin" not in users:
    sys.exit("the user listing does not hold admin")
print(uid, "still exists" if uid in users else "does not exist", f"({len(users)} user(s) listed)")
sys.exit(1 if uid in users else 0)' "$1" <<<"$json"
}
add_user() { # add_user <uid> <display name>: a user with the run's throwaway admin password (the test reads that one)
  OC_PASS=$(<"$PRIV/admin-password") podman exec -e OC_PASS -u www-data nextcloud-app \
    php occ user:add --password-from-env --display-name "$2" "$1" >/dev/null
}
webdav_roundtrip() { # webdav_roundtrip <user>: PUT and DELETE a small file through the public URL (120 s each)
  python3 -I - "$PUBLIC_URL" "$1" "$PRIV/admin-password" <<'PY'
import base64, sys, time, urllib.request, uuid
base, user, password_file = sys.argv[1:4]
with open(password_file) as handle:
    password = handle.read().strip()
auth = 'Basic ' + base64.b64encode(f'{user}:{password}'.encode()).decode()
url = f'{base}/remote.php/dav/files/{user}/ci-roundtrip-{uuid.uuid4().hex[:8]}.txt'
for method, data in (('PUT', b'roundtrip'), ('DELETE', None)):
    started = time.monotonic()
    request = urllib.request.Request(url, data=data, method=method, headers={'Authorization': auth})
    with urllib.request.urlopen(request, timeout=120) as response:
        print(f'{method} as {user}: HTTP {response.status} in {time.monotonic() - started:.1f} s')
PY
}
fault_refuses_post() { # the fault location refuses a POST on a WOPI contents path with nginx's own 403
  local out code
  out=$(curl -s -m 10 -X POST -w '\n%{http_code}' "$LOCAL_URL/index.php/apps/richdocuments/wopi/files/1_ci-precheck/contents" || true)
  code=${out##*$'\n'}
  printf 'POST answered %s%s\n' "$code" "$([[ $out == *nginx* ]] && echo ' (nginx error page)')"
  [[ $code == 403 && $out == *nginx* ]]
}
putfile_refused() { # putfile_refused <gateway log>: the gateway answered 403 to Collabora's PutFile at least once
  local n
  n=$(grep -E '"POST [^"]*/apps/richdocuments/wopi/files/[^/" ]+/contents[^"]*" 403 ' "$1" | grep -vc 'ci-precheck' || true)
  printf '%s PutFile request(s) refused with 403\n' "$n"
  grep -E '"POST [^"]*/apps/richdocuments/wopi/files/[^/" ]+/contents[^"]*" 403 ' "$1" | grep -v 'ci-precheck' | head -n 3 || true
  ((n > 0))
}
restore_gateway() { # the repo gateway.conf again, the gateway restarted
  install -m 644 "$REPO/config/gateway.conf" "$HOME/.config/nextcloud/gateway.conf"
  systemctl --user restart nextcloud-gateway.service
}
undo_edit_fault() { # edit_groups unset, the group and ci-viewer deleted (each step tolerates "not there")
  occ config:app:delete richdocuments edit_groups >/dev/null || true
  occ group:delete ci-office-editors >/dev/null || true
  occ user:delete ci-viewer >/dev/null || true
}
remove_welcome_users() { # the users of the welcome cases deleted (each step tolerates "not there")
  occ user:delete ci-welcome-escape >/dev/null 2>&1 || true
  occ user:delete ci-welcome-stuck >/dev/null 2>&1 || true
}
gateway_conf_is_repo() {
  if cmp -s "$REPO/config/gateway.conf" "$HOME/.config/nextcloud/gateway.conf"; then
    echo 'gateway.conf is the repo copy'
    return 0
  fi
  echo 'gateway.conf differs from the repo copy'
  return 1
}
test_steps() { grep -E '^(loaded|welcome overlay|edited|saved|ci-fault): |AssertionError|Error: ' "$1" | tail -n 10 || true; }
# failed_with <log> <fixed string>: the test's final exception (the last line of its traceback) holds the string.
# An exception raised after the expected one (in the cleanup, or chained to it) would be the final one instead.
failed_with() {
  local last
  last=$(grep -E '^[A-Za-z_][A-Za-z0-9_.]*(Error|Exception): ' "$1" | tail -n 1 || true)
  printf 'final exception: %s\n' "${last:-none}"
  [[ -n $last && $last == *"$2"* ]]
}

# run_test <log> <test file>: the test's exit code; its output (WOPI tokens redacted) in <log>
run_test() { "$WORK/pw/bin/python" "$2" 2>&1 | redact >"$1"; }
# run_faulted <log> <fault>: the same with a fault script in every frame of the test's page (page_fault.py)
run_faulted() { "$WORK/pw/bin/python" "$HERE/page_fault.py" "$2" "$REPO/tests/office_browser.py" 2>&1 | redact >"$1"; }

# scrub_results <results dir> <private dir>: the generated passwords (the files in <private dir>) and the token
# patterns of redact() out of every file under <results dir>; exit 1 if a password or a settings token is left.
scrub_results() {
  python3 -I - "$1" "$2" <<'PY'
import os, re, sys
res, priv = sys.argv[1:3]
values = []
if os.path.isdir(priv):
    for name in os.listdir(priv):
        with open(os.path.join(priv, name)) as handle:
            value = handle.read().strip()
        if len(value) >= 8:
            values.append(value)
patterns = [(re.compile(r'(access_token(?:_ttl)?=)[^&"\s]+'), r'\1<redacted>'),
            (re.compile(r'("access_token"\s*:\s*")[^"]+'), r'\1<redacted>'),
            (re.compile(r'(richdocuments(?:/|%2[Ff]|%252[Ff])settings(?:/|%2[Ff]|%252[Ff])[A-Za-z]+config'
                        r'(?:/|%2[Ff]|%252[Ff]))[^/%?&"\s]+'), r'\1<redacted>'),
            (re.compile(r'(admin_console\.password:\s*)\S+'), r'\1<redacted>')]
# A settings-token shape that the patterns did not reach (under another path prefix, say) fails the scrub.
token_left = re.compile(r'(?:user|system)config(?:/|%2[Ff]|%252[Ff])[A-Za-z0-9]{24,}')
changed = left = 0
for root, _, files in os.walk(res):
    for name in files:
        path = os.path.join(root, name)
        with open(path, encoding='utf-8', errors='surrogateescape') as handle:
            text = handle.read()
        new = text
        for value in values:
            new = new.replace(value, '***')
        for pattern, replacement in patterns:
            new = pattern.sub(replacement, new)
        if new != text:
            with open(path, 'w', encoding='utf-8', errors='surrogateescape') as handle:
                handle.write(new)
            changed += 1
        if any(value in new for value in values) or token_left.search(new):
            left += 1
print(f'{len(values)} generated password(s); {changed} file(s) changed; '
      f'{left} file(s) still holding a password or a settings token')
sys.exit(1 if left else 0)
PY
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

# ---- phases ----------------------------------------------------------------------------------------------------
phase_prep() {
  mkdir -p "$RES" "$PRIV"
  chmod 700 "$PRIV"
  say 'runner'
  {
    printf 'os: %s\n' "$(lsb_release -ds)"
    printf 'kernel: %s\n' "$(uname -r)"
    printf 'cpus: %s\n' "$(nproc)"
    free -m | awk 'NR == 2 { print "memory_mib: " $2 }'
    df -h / | awk 'NR == 2 { print "root_fs: size " $2 ", free " $4 }'
    printf 'systemd: %s\n' "$(systemctl --version | head -n 1)"
    printf 'commit: %s\n' "$(git -C "$REPO" rev-parse HEAD)"
  } | tee "$RES/runner.txt"
  say 'packages: rootless Podman (Ubuntu 24.04 ships 4.9.3) and what it needs'
  # The log belongs to the runner user: only apt-get runs as root (SC2024 is about that on purpose).
  # shellcheck disable=SC2024
  if ! sudo apt-get update -q >"$RES/apt.log" 2>&1; then
    tail -n 30 "$RES/apt.log"
    exit 1
  fi
  # shellcheck disable=SC2024
  if ! sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q podman dbus-user-session uidmap slirp4netns passt \
    netavark aardvark-dns fuse-overlayfs crun catatonit python3-venv >>"$RES/apt.log" 2>&1; then
    tail -n 30 "$RES/apt.log"
    exit 1
  fi
  check prep 'podman 4.9.3 installed' bash -c "podman --version | grep -F ' 4.9.3'"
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
    info userenv 'subordinate ids added' "$(grep "^$user:" /etc/subuid /etc/subgid)"
  fi
  sudo loginctl enable-linger "$user"
  for i in $(seq 1 60); do
    [[ -S /run/user/$uid/systemd/private && -S /run/user/$uid/bus ]] && break
    if ((i == 30)); then # dbus.socket may need a nudge on a fresh user manager
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user daemon-reload || true
      XDG_RUNTIME_DIR=/run/user/$uid systemctl --user start dbus.socket || true
    fi
    sleep 1
  done
  export XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus
  printf 'XDG_RUNTIME_DIR=%s\nDBUS_SESSION_BUS_ADDRESS=%s\n' "$XDG_RUNTIME_DIR" "$DBUS_SESSION_BUS_ADDRESS" >>"$GITHUB_ENV"
  check userenv 'user manager runs with linger (private socket and user bus)' \
    test -S "/run/user/$uid/systemd/private" -a -S "/run/user/$uid/bus"
  check userenv 'systemctl --user answers' systemctl --user show -p Version --value
  podman system migrate >/dev/null 2>&1 || true # only matters when subordinate ids were just added
  if ! podman unshare true 2>/dev/null; then
    sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0
    info userenv 'apparmor_restrict_unprivileged_userns set to 0' 'rootless podman could not create a user namespace'
  fi
  check userenv 'rootless podman creates a user namespace' podman unshare true
  check userenv 'podman 4.9.3 rootless with netavark' bash -c \
    "podman info --format '{{.Version.Version}} rootless={{.Host.Security.Rootless}} network={{.Host.NetworkBackend}}' | grep -x '4.9.3 rootless=true network=netavark'"
  check userenv 'Quadlet user generator present' test -x /usr/lib/systemd/user-generators/podman-user-generator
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

phase_install() {
  local env=$HOME/.config/nextcloud/nextcloud.env rc
  say 'throwaway passwords of this run: generated here, masked before any use'
  new_secret "$PRIV/db-password"
  new_secret "$PRIV/admin-password"
  new_secret "$PRIV/office-password"
  podman secret create nextcloud-office-password "$PRIV/office-password" >/dev/null
  say 'scripts/install.sh, first run: it writes nextcloud.env and stops for the review'
  if (cd "$REPO" && scripts/install.sh) >"$RES/install-1.log" 2>&1; then rc=0; else rc=$?; fi
  cat "$RES/install-1.log"
  check install 'first run created nextcloud.env and stopped for the review' bash -c \
    "test $rc = 0 && test -f '$env' && grep -F 'then run' '$RES/install-1.log'"
  gate install
  say 'the review: per-host settings of this runner'
  set_env_key "$env" HOST_BIND 0.0.0.0
  set_env_key "$env" NEXTCLOUD_PUBLIC_URL "$PUBLIC_URL"
  set_env_key "$env" COLLABORA_SERVER_NAME "$LAN_IP:18081"
  set_env_key "$env" NEXTCLOUD_TRUSTED_DOMAINS "localhost 127.0.0.1 $LAN_IP"
  say 'scripts/install.sh, second run: app image, units, Nextcloud setup, Office, smoke test'
  if (cd "$REPO" && scripts/install.sh --db-password-file "$PRIV/db-password" \
    --admin-password-file "$PRIV/admin-password") >"$RES/install-2.log" 2>&1; then rc=0; else rc=$?; fi
  tail -n 60 "$RES/install-2.log"
  check install 'install.sh finished: Office configured, smoke test passed' bash -c \
    "test $rc = 0 && grep -F 'is installed and healthy' '$RES/install-2.log'"
  gate install
  check install 'the four public containers run their pinned images' containers_run_pinned
  info install 'nextcloud-app image (built from Containerfile, base pinned by digest)' \
    "$(podman inspect --format '{{.ImageName}} {{.Image}}' nextcloud-app 2>&1)"
  info install 'richdocuments app version' "$(occ app:list --output=json 2>/dev/null |
    python3 -I -c 'import json, sys; print(json.load(sys.stdin)["enabled"].get("richdocuments"))' 2>&1)"
  gate install
}

phase_playwright() {
  python3 -m venv "$WORK/pw"
  "$WORK/pw/bin/pip" install --quiet --require-hashes --only-binary=:all: -r "$HERE/requirements-playwright.txt"
  if ! "$WORK/pw/bin/python" -m playwright install --with-deps chromium >"$RES/playwright-install.log" 2>&1; then
    tail -n 30 "$RES/playwright-install.log"
    exit 1
  fi
  check playwright 'Chromium starts headless' "$WORK/pw/bin/python" -c \
    'from playwright.sync_api import sync_playwright
with sync_playwright() as p:
    b = p.chromium.launch(headless=True)
    print("Chromium", b.version)
    b.close()'
  gate playwright
}

phase_office() {
  local label=${1:?office needs a label} log rc
  log=$RES/office-$label.log
  say "tests/office_browser.py ($label)"
  if run_test "$log" "$REPO/tests/office_browser.py"; then rc=0; else rc=$?; fi
  cat "$log"
  check "office-$label" 'tests/office_browser.py exited 0' exit_is "$rc" 0
  check "office-$label" 'it opened, edited and saved the ODT' log_has "$log" "$SUCCESS_LINE"
  info "office-$label" 'steps' "$(test_steps "$log")"
  gate "office-$label"
}

phase_restart() {
  local rc
  container_ids >"$WORK/ids-before-restart"
  say 'systemctl --user stop nextcloud.target: every container of the stack must go'
  systemctl --user stop nextcloud.target
  check restart 'all five containers are gone after the stop' no_containers
  info restart 'unit states after the stop' "$(systemctl --user is-active nextcloud-db.service nextcloud-redis.service \
    nextcloud-app.service nextcloud-office.service nextcloud-gateway.service 2>&1 | paste -sd ' ' -)"
  gate restart
  say 'systemctl --user start nextcloud.target'
  systemctl --user start nextcloud.target
  check restart 'Collabora discovery is served on the public URL again' wait_discovery 600
  gate restart
  if (cd "$REPO" && tests/smoke.sh --timeout 900 --public-url "$PUBLIC_URL") >"$RES/smoke-after-restart.log" 2>&1; then
    rc=0
  else
    rc=$?
  fi
  tail -n 40 "$RES/smoke-after-restart.log"
  check restart 'tests/smoke.sh passes after the restart' exit_is "$rc" 0
  check restart 'every container runs again, each a new one' all_new_containers "$WORK/ids-before-restart"
  gate restart
}

phase_original() {
  local label=${1:?original needs a label} log rc
  log=$RES/original-$label.log
  git -C "$REPO" show "$ORIGINAL_COMMIT:tests/office_browser.py" >"$WORK/office_browser_original.py"
  say "tests/office_browser.py as of ${ORIGINAL_COMMIT:0:7} ($label), for the record"
  if run_test "$log" "$WORK/office_browser_original.py"; then rc=0; else rc=$?; fi
  cat "$log"
  info "original-$label" "the ${ORIGINAL_COMMIT:0:7} test on this fresh install: exit $rc (the defect: the word count read at once, #welcome-close never visible)" \
    "$(grep -E 'line [0-9]+, in main|Error' "$log" | tail -n 4)"
}

phase_negative_save() {
  local label=${1:?negative-save needs a label} conf=$HOME/.config/nextcloud/gateway.conf log rc
  log=$RES/negative-save-$label.log
  say 'fault: the gateway refuses WOPI PutFile (POST .../wopi/files/<id>/contents); GetFile and the rest still work'
  python3 -I - "$conf" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
anchor = '    location / {\n'
assert text.count(anchor) == 1, 'location / not found exactly once'
fault = (
    '    # CI fault (negative case): WOPI PutFile is refused, GetFile is passed on.\n'
    '    location ~ ^(/index\\.php)?/apps/richdocuments/wopi/files/[^/]+/contents$ {\n'
    '        limit_except GET { deny all; }\n'
    '        proxy_pass http://nextcloud-app:80;\n'
    '        proxy_set_header Host $http_host;\n'
    '        proxy_set_header X-Forwarded-Host $http_host;\n'
    '        proxy_set_header X-Forwarded-Proto $nextcloud_forwarded_proto;\n'
    '        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;\n'
    '        proxy_set_header X-Real-IP $remote_addr;\n'
    '    }\n\n')
with open(path, 'w') as out:
    out.write(text.replace(anchor, fault + anchor))
print('fault location added before "location /"')
PY
  # An abort below (a failed gate, an error) must not leave the fault in place for the cases after this one.
  trap 'say "fault removed on exit: the repo gateway.conf again"; restore_gateway' EXIT
  systemctl --user restart nextcloud-gateway.service
  check negative-save 'the gateway answers again with the fault in place' wait_http "$LOCAL_URL/status.php" 200 180
  check negative-save 'the fault refuses a POST on a WOPI contents path' fault_refuses_post
  # No GET probe: a WOPI request without a token answers slowly with 500. That GetFile still passes is shown by
  # the test itself below (the document loads and the edit reaches it).
  # Run 52163993632: the first WebDAV upload after the gateway restart took about 30 s once (the test's own
  # 30 s limit). A round trip with a longer limit first, so the case below starts on a settled stack.
  check negative-save 'a WebDAV upload and delete work through the faulted gateway' webdav_roundtrip admin
  gate negative-save
  say "tests/office_browser.py with saving refused ($label): it must fail at its save check"
  if run_test "$log" "$REPO/tests/office_browser.py"; then rc=0; else rc=$?; fi
  cat "$log"
  podman logs nextcloud-gateway 2>&1 | redact >"$RES/negative-save-$label-gateway.log" || true
  say 'fault removed: the repo gateway.conf again'
  trap - EXIT
  restore_gateway
  check negative-save 'the test failed' exit_is "$rc" nonzero
  check negative-save 'at its save check' failed_with "$log" 'AssertionError: Office edit did not reach Nextcloud WebDAV'
  check negative-save 'after the edit had reached the document' log_has "$log" "edited: the status bar shows '7 words, 51 characters'"
  check negative-save 'without reporting a saved edit' log_lacks "$log" "$SUCCESS_LINE"
  check negative-save 'the gateway refused PutFile during the run' putfile_refused "$RES/negative-save-$label-gateway.log"
  check negative-save 'the repo gateway.conf is back' gateway_conf_is_repo
  check negative-save 'the gateway answers again' wait_http "$LOCAL_URL/status.php" 200 180
  info negative-save 'steps' "$(test_steps "$log")"
  gate negative-save
}

phase_negative_edit() {
  local label=${1:?negative-edit needs a label} log rc
  log=$RES/negative-edit-$label.log
  say 'fault: richdocuments lets only the empty group ci-office-editors edit; the test runs as ci-viewer, no admin'
  # richdocuments always lets admins edit (edit_groups does not apply to them), so this case needs another user. The
  # test reads its password from the admin secret: ci-viewer gets that same throwaway password (masked at generation).
  trap 'say "fault removed on exit: edit_groups unset, the group and ci-viewer deleted"; undo_edit_fault' EXIT
  occ group:add ci-office-editors >/dev/null
  occ config:app:set richdocuments edit_groups --value ci-office-editors >/dev/null
  add_user ci-viewer 'CI viewer'
  check negative-edit 'edit_groups is the empty group' edit_groups_is ci-office-editors
  check negative-edit 'ci-viewer is neither an admin nor in ci-office-editors' viewer_may_not_edit
  check negative-edit 'ci-viewer signs in to WebDAV: upload and delete' webdav_roundtrip ci-viewer
  gate negative-edit
  say "tests/office_browser.py as ci-viewer with editing refused ($label): it must fail without an edit"
  export NEXTCLOUD_TEST_USER=ci-viewer
  if run_test "$log" "$REPO/tests/office_browser.py"; then rc=0; else rc=$?; fi
  unset NEXTCLOUD_TEST_USER
  cat "$log"
  say 'fault removed: edit_groups unset, the group and ci-viewer deleted'
  trap - EXIT
  undo_edit_fault
  check negative-edit 'the test failed' exit_is "$rc" nonzero
  check negative-edit 'after the document had loaded' log_has "$log" "loaded: the status bar shows '4 words, 30 characters'"
  check negative-edit 'at its edit check (not a load failure)' failed_with "$log" 'AssertionError: Typing did not change the document'
  check negative-edit 'no edit reached the document' log_lacks "$log" 'edited: the status bar shows'
  check negative-edit 'without reporting a saved edit' log_lacks "$log" "$SUCCESS_LINE"
  check negative-edit 'edit_groups is unset again' edit_groups_is ''
  check negative-edit 'ci-viewer is gone' user_gone ci-viewer
  info negative-edit 'steps' "$(test_steps "$log")"
  gate negative-edit
}

phase_welcome() {
  local mode=${1:?welcome needs escape or stuck} user fault log rc
  case $mode in
    escape) user=ci-welcome-escape fault=welcome-click-lost ;;
    stuck) user=ci-welcome-stuck fault=welcome-stuck ;;
    *) echo "welcome: unknown mode $mode" >&2; exit 2 ;;
  esac
  log=$RES/welcome-$mode.log
  # Collabora shows its welcome overlay to a user who has not closed it yet (kept per user): a new user sees it.
  say "a new user who has not seen the welcome overlay: $user"
  # The trap runs outside this function's scope (set -e), so it names no local variable.
  trap 'say "welcome users removed on exit"; remove_welcome_users' EXIT
  add_user "$user" "CI welcome $mode"
  check "welcome-$mode" "$user signs in to WebDAV: upload and delete" webdav_roundtrip "$user"
  gate "welcome-$mode"
  say "tests/office_browser.py as $user with the fault $fault"
  export NEXTCLOUD_TEST_USER=$user
  if run_faulted "$log" "$fault"; then rc=0; else rc=$?; fi
  unset NEXTCLOUD_TEST_USER
  cat "$log"
  trap - EXIT
  remove_welcome_users
  check "welcome-$mode" 'the fault was in the page' log_has "$log" "ci-fault: $fault set for every frame of the page"
  check "welcome-$mode" 'the overlay showed and its click event was stopped' log_has "$log" 'ci-fault: click event on #welcome-close stopped'
  if [[ $mode == escape ]]; then
    check welcome-escape 'the test closed the overlay with Escape' log_has "$log" 'welcome overlay: closed with Escape'
    check welcome-escape 'tests/office_browser.py exited 0' exit_is "$rc" 0
    check welcome-escape 'it opened, edited and saved the ODT' log_has "$log" "$SUCCESS_LINE"
  else
    check welcome-stuck 'Escape was stopped too' log_has "$log" 'ci-fault: Escape keydown stopped'
    check welcome-stuck 'the test failed' exit_is "$rc" nonzero
    check welcome-stuck 'after the document had loaded' log_has "$log" "loaded: the status bar shows '4 words, 30 characters'"
    check welcome-stuck "at its overlay check: 'stayed open'" failed_with "$log" "AssertionError: Collabora's welcome overlay stayed open"
    check welcome-stuck 'without typing into the document' log_lacks "$log" 'edited: the status bar shows'
    check welcome-stuck 'without reporting a saved edit' log_lacks "$log" "$SUCCESS_LINE"
  fi
  check "welcome-$mode" "$user is gone" user_gone "$user"
  info "welcome-$mode" 'steps' "$(test_steps "$log")"
  gate "welcome-$mode"
}

phase_scrub_selftest() { # redact() and scrub_results on generated sample lines; changes nothing on the machine
  local dir=$WORK/scrub-selftest rc kept
  local tok=CiSelfTestSettingsToken0123456789 wopi=CiSelfTestWopiToken0123456789xyz pw=CiSelfTestPassword0123456789abcd
  mkdir -p "$dir/res" "$dir/priv" "$dir/res-other"
  printf '%s' "$pw" >"$dir/priv/admin-password"
  # The shapes seen in the gateway's and the app's access logs, URL-encoded variants (once, twice), the WOPI token in a
  # query and in JSON, a generated password; documentation-range client address.
  cat >"$dir/sample.log" <<EOF
192.0.2.11 - - [01/Jan/2026:00:00:00 +0000] "GET /apps/richdocuments/settings/userconfig/$tok/browsersetting/browsersetting.json HTTP/1.1" 200 113 "-" "COOLWSD HTTP Agent" "-"
192.0.2.11 - - [01/Jan/2026:00:00:00 +0000] "GET /apps/richdocuments/settings/userconfig/$tok/template/Simple.odp?identifier=70 HTTP/1.0" 200 14810 "-" "COOLWSD HTTP Agent"
fetch https%3A%2F%2Fnextcloud.example%2Fapps%2Frichdocuments%2Fsettings%2Fsystemconfig%2F$tok%2Fautotext%2Fx.bau
wopi https%253A%252F%252Fnextcloud.example%252Fapps%252Frichdocuments%252Fsettings%252Fuserconfig%252F$tok%252Fwordbook%252Fx.dic
192.0.2.11 - - [01/Jan/2026:00:00:00 +0000] "POST /index.php/apps/richdocuments/wopi/settings/upload?access_token=$wopi&access_token_ttl=1767225600000&no_auth_header=1&fileId=%2Fsettings%2Fuserconfig%2Fbrowsersetting%2Fbrowsersetting.json HTTP/1.1" 200 256 "-" "COOLWSD HTTP Agent" "-"
{"access_token": "$wopi", "access_token_ttl": 0}
admin password $pw
EOF
  kept=('/apps/richdocuments/settings/userconfig/<redacted>/browsersetting/browsersetting.json'
    '/apps/richdocuments/settings/userconfig/<redacted>/template/Simple.odp?identifier=70'
    'richdocuments%2Fsettings%2Fsystemconfig%2F<redacted>%2Fautotext%2Fx.bau'
    'richdocuments%252Fsettings%252Fuserconfig%252F<redacted>%252Fwordbook%252Fx.dic'
    'access_token=<redacted>&access_token_ttl=<redacted>&no_auth_header=1'
    'fileId=%2Fsettings%2Fuserconfig%2Fbrowsersetting%2Fbrowsersetting.json'
    '{"access_token": "<redacted>", "access_token_ttl": 0}')
  redact <"$dir/sample.log" >"$dir/redacted.log"
  check scrub-selftest 'redact(): no settings token left' log_lacks "$dir/redacted.log" "$tok"
  check scrub-selftest 'redact(): no WOPI token left' log_lacks "$dir/redacted.log" "$wopi"
  for s in "${kept[@]}"; do
    check scrub-selftest "redact() keeps: $s" log_has "$dir/redacted.log" "$s"
  done
  cp "$dir/sample.log" "$dir/res/sample.log"
  if scrub_results "$dir/res" "$dir/priv"; then rc=0; else rc=$?; fi
  check scrub-selftest 'scrub_results exits 0 on the samples' exit_is "$rc" 0
  check scrub-selftest 'scrub_results: no settings token left' log_lacks "$dir/res/sample.log" "$tok"
  check scrub-selftest 'scrub_results: no WOPI token left' log_lacks "$dir/res/sample.log" "$wopi"
  check scrub-selftest 'scrub_results: no generated password left' log_lacks "$dir/res/sample.log" "$pw"
  for s in "${kept[@]}" 'admin password ***'; do
    check scrub-selftest "scrub_results keeps: $s" log_has "$dir/res/sample.log" "$s"
  done
  printf 'GET /settings/userconfig/%s/browsersetting/browsersetting.json\n' "$tok" >"$dir/res-other/other.log"
  if scrub_results "$dir/res-other" "$dir/priv"; then rc=0; else rc=$?; fi
  check scrub-selftest 'scrub_results fails on a settings token under another path prefix' exit_is "$rc" nonzero
  gate scrub-selftest
}

phase_final() {
  local c
  mkdir -p "$RES"
  {
    podman ps -a --format '{{.Names}} {{.Image}} {{.Status}}'
    echo
    for c in "${CONTAINERS[@]}"; do
      podman inspect --format '{{.Name}} {{.ImageName}} {{.Image}}' "$c" 2>/dev/null || echo "$c: no container"
    done
    echo
    systemctl --user list-units 'nextcloud*' --all --no-pager
  } >"$RES/state.txt" 2>&1 || true
  for c in nextcloud-office nextcloud-gateway nextcloud-app; do
    podman logs --tail 800 "$c" >"$RES/log-$c.txt" 2>&1 || true
  done
  say 'scrub: the generated passwords, WOPI and settings tokens out of every result file'
  scrub_results "$RES" "$PRIV"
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

phase=${1:?'usage: run.sh <phase> [label]'}
shift
mkdir -p "$RES"
case $phase in
  prep) phase_prep ;;
  userenv) phase_userenv ;;
  images) phase_images ;;
  install) phase_install ;;
  playwright) phase_playwright ;;
  office) phase_office "$@" ;;
  restart) phase_restart ;;
  original) phase_original "$@" ;;
  negative-save) phase_negative_save "$@" ;;
  negative-edit) phase_negative_edit "$@" ;;
  welcome) phase_welcome "$@" ;;
  final) phase_final ;;
  scrub-selftest) phase_scrub_selftest ;;
  *) echo "unknown phase $phase" >&2; exit 2 ;;
esac
