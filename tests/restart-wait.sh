#!/usr/bin/env bash
# tests/restart-wait.sh: pins the helpers in scripts/app.sh that keep a restart from failing
# scripts/install.sh (and the other scripts) silently:
#   app_retry / app_occ_retry   an occ call that must succeed is retried within a bound and,
#                               when it still fails, what occ printed is shown - its standard
#                               output too, where occ reports an unhandled exception
#   app_wait_ready              after a restart, status.php and occ status on two checks in a row
#   app_pin_bridge_mac          the bridge keeps its MAC address (netavark < 1.9 lets it move when
#                               a container joins or leaves, and the app's name lookups stall)
# and the places that use them (install.sh, configure-office.sh, the other scripts, the gateway
# unit's ExecStartPre).
#
# podman, curl and ip are doubles written into each test's own bin directory, first on PATH:
# nothing here reaches a real container, network namespace or user manager.
#
#   tests/restart-wait.sh [name-filter]
# shellcheck disable=SC2030,SC2031 # every test runs in a subshell on purpose
# shellcheck source-path=SCRIPTDIR
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
REPO=$(cd "$HERE/.." && pwd -P)
FILTER=${1:-}
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/nextcloud-restart-wait-tests.XXXXXX")
trap 'rm -rf "$ROOT"' EXIT
npass=0 nfail=0
FAILED=()

die_t() { printf 'ASSERTION FAILED: %s\n' "$*" >&2; exit 1; }
eq() { [[ $1 == "$2" ]] || die_t "${3:-value}: expected [$2] got [$1]"; }
has() { [[ $1 == *"$2"* ]] || die_t "${3:-output} lacks [$2] in:"$'\n'"$1"; }
lacks() { [[ $1 != *"$2"* ]] || die_t "${3:-output} has [$2] in:"$'\n'"$1"; }
count() { local n; n=$(wc -l <"$1" 2>/dev/null) || n=0; printf '%s' "${n:-0}"; }

# ---- doubles ------------------------------------------------------------------------------------
# $FAKE/podman: exec occ (plan in $S/occ-plan: one line per call, the last one repeats, rc|stdout|stderr),
#               network exists/inspect, ps, unshare --rootless-netns
# $FAKE/curl:   status.php (plan in $S/status-plan)
# $FAKE/ip:     -br link show dev <br> prints $S/bridge-mac; link set ... is recorded in $S/ip.calls
make_doubles() {
  mkdir -p "$FAKE"
  cat >"$FAKE/podman" <<'EOF'
#!/usr/bin/env bash
S=${FAKE_STATE:?}
printf '%s\n' "$*" >>"$S/podman.calls"
case "${1:-} ${2:-}" in
  'exec -u')
    shift 6 # exec -u www-data nextcloud-app php /var/www/html/occ
    printf '%s\n' "$*" >>"$S/occ.calls"
    n=$(wc -l <"$S/occ.calls")
    mapfile -t plan <"$S/occ-plan"
    line=${plan[n - 1]:-${plan[${#plan[@]} - 1]}}
    IFS='|' read -r rc out err <<<"$line"
    [[ -z $out ]] || printf '%b\n' "$out" # \n in a plan line is a line break
    [[ -z $err ]] || printf '%b\n' "$err" >&2
    exit "$rc" ;;
  'network exists') [[ -f $S/network ]]; exit ;;
  'network inspect') cat "$S/bridge" 2>/dev/null; exit 0 ;;
  'ps -q') cat "$S/attached" 2>/dev/null; exit 0 ;;
  'unshare --rootless-netns')
    shift 2
    if [[ -f $S/unshare-fails ]]; then echo 'Error: cannot join the rootless network namespace' >&2; exit 125; fi
    exec "$@" ;;
esac
echo "podman double: unexpected call: $*" >&2
exit 99
EOF
  cat >"$FAKE/curl" <<'EOF'
#!/usr/bin/env bash
S=${FAKE_STATE:?}
printf '%s\n' "$*" >>"$S/curl.calls"
n=$(wc -l <"$S/curl.calls")
mapfile -t plan <"$S/status-plan"
state=${plan[n - 1]:-${plan[${#plan[@]} - 1]}}
case $state in
  up) echo '{"installed":true,"maintenance":false,"needsDbUpgrade":false,"version":"35.0.1.2","versionstring":"35.0.1","edition":"","productname":"Nextcloud","extendedSupport":false}' ;;
  upgrade) echo '{"installed":true,"maintenance":true,"needsDbUpgrade":true,"version":"35.0.1.2","versionstring":"35.0.1","edition":"","productname":"Nextcloud","extendedSupport":false}' ;;
  *) echo 'curl: (28) Operation timed out' >&2; exit 28 ;;
esac
EOF
  cat >"$FAKE/ip" <<'EOF'
#!/usr/bin/env bash
S=${FAKE_STATE:?}
printf '%s\n' "$*" >>"$S/ip.calls"
if [[ $* == "-br link show dev "* ]]; then
  [[ -f $S/bridge-mac ]] || { echo "Device \"$5\" does not exist." >&2; exit 1; }
  printf '%-16s UP             %s <BROADCAST,MULTICAST,UP,LOWER_UP>\n' "$5" "$(cat "$S/bridge-mac")"
  exit 0
fi
[[ $* == "link set dev "*" address "* ]] && exit 0
echo "ip double: unexpected call: $*" >&2
exit 99
EOF
  chmod +x "$FAKE/podman" "$FAKE/curl" "$FAKE/ip"
}
occ_plan() { printf '%s\n' "$@" >"$FAKE_STATE/occ-plan"; }
status_plan() { printf '%s\n' "$@" >"$FAKE_STATE/status-plan"; }
EXC='An unhandled exception has been thrown:'
DNS='could not translate host name "nextcloud-db" to address: Temporary failure in name resolution'

# ---- app_occ_retry / app_retry ------------------------------------------------------------------
t_occ_retry_first_try_prints_standard_output_only() {
  occ_plan '0|Set mode for background jobs to '"'"'cron'"'"'|'
  local out err rc=0
  out=$(app_occ_retry 30 background:cron 2>"$T/err") || rc=$?
  err=$(<"$T/err")
  eq "$rc" 0 "exit code"
  eq "$out" "Set mode for background jobs to 'cron'" "stdout"
  eq "$err" "" "nothing on stderr when the first call works"
  eq "$(count "$FAKE_STATE/occ.calls")" 1 "occ calls"
}
t_occ_retry_rides_out_a_stall() {
  occ_plan "1|$EXC|" "1|$EXC|" "0|done|"
  local out err rc=0
  out=$(app_occ_retry 30 background:cron 2>"$T/err") || rc=$?
  err=$(<"$T/err")
  eq "$rc" 0 "exit code after two failures and a success"
  eq "$out" 'done' "stdout of the successful call only"
  eq "$(count "$FAKE_STATE/occ.calls")" 3 "occ calls"
  has "$err" 'occ background:cron failed (exit code 1, attempt 1); trying again'
  has "$err" 'occ background:cron succeeded at attempt 3'
  lacks "$err" "$EXC" "an exception of a call that was retried successfully is not shown"
}
# The defect: install.sh ran `app_occ background:cron >/dev/null` and occ prints its unhandled
# exception on standard output, so the script stopped with exit code 1 and no message at all.
t_occ_retry_final_failure_shows_what_occ_printed_on_stdout() {
  occ_plan "1|$EXC\\nDbalException: Failed to connect to the database: $DNS|"
  local err rc=0 started=$SECONDS
  app_occ_retry 1 background:cron >/dev/null 2>"$T/err" || rc=$?
  err=$(<"$T/err")
  eq "$rc" 1 "occ's exit code is returned"
  has "$err" "$EXC" "the exception occ printed on stdout"
  has "$err" "$DNS" "the reason"
  has "$err" 'occ background:cron failed' "the summary line"
  ((SECONDS - started <= 5)) || die_t "the 1 s bound took $((SECONDS - started)) s"
  (($(count "$FAKE_STATE/occ.calls") >= 2)) || die_t "it was not retried"
}
t_occ_retry_shows_stderr_too_and_returns_the_exit_code() {
  occ_plan '3||PHP Fatal error: Allowed memory size exhausted'
  local err rc=0
  app_occ_retry 0 status >/dev/null 2>"$T/err" || rc=$?
  err=$(<"$T/err")
  eq "$rc" 3 "exit code"
  has "$err" 'PHP Fatal error: Allowed memory size exhausted'
  eq "$(count "$FAKE_STATE/occ.calls")" 1 "a bound of 0 makes one attempt"
}
t_occ_retry_long_output_is_cut_after_25_lines() {
  local long i
  long=$EXC
  for i in $(seq 1 40); do long+="\\n#$i /var/www/html/lib/private/x.php(1): f()"; done
  occ_plan "1|$long|"
  app_occ_retry 0 status >/dev/null 2>"$T/err" || true
  has "$(<"$T/err")" '... and 16 more line(s)'
}
t_retry_runs_a_shell_function_and_stops_on_its_success() {
  # shellcheck disable=SC2317 # called through app_retry
  step() { [[ $(count "$FAKE_STATE/occ.calls") -ge 1 ]] && { echo installed; return 0; }; app_occ app:getpath x; }
  occ_plan '1|App "x" not found|'
  local out rc=0
  out=$(app_retry 30 'occ app:install x' step 2>/dev/null) || rc=$?
  eq "$rc" 0 "exit code"
  eq "$out" installed "stdout"
}
t_retry_bound_comes_from_the_environment_and_is_validated() {
  eq "$OCC_RETRY_S" 180 "default"
  eq "$(NEXTCLOUD_OCC_RETRY_S=45 bash -c '. "$1/scripts/lib/quadlet-lib.sh"; REPO=$1; . "$1/scripts/app.sh"; echo "$OCC_RETRY_S"' _ "$REPO")" 45 "override"
  eq "$(NEXTCLOUD_OCC_RETRY_S='1;x' bash -c '. "$1/scripts/lib/quadlet-lib.sh"; REPO=$1; . "$1/scripts/app.sh"; echo "$OCC_RETRY_S"' _ "$REPO")" 180 "a value that is no number"
}

# ---- app_wait_ready -----------------------------------------------------------------------------
t_wait_ready_needs_two_good_checks() {
  status_plan up
  occ_plan '0|installed: true|'
  local rc=0
  app_wait_ready 30 2>"$T/err" || rc=$?
  eq "$rc" 0 "exit code"
  eq "$(count "$FAKE_STATE/occ.calls")" 2 "occ status calls"
  has "$(<"$T/err")" 'status.php: version 35.0.1, maintenance false; occ status runs (two checks in a row'
}
# What the update path saw: status.php answers once right after the restart, then the app stalls.
t_wait_ready_catches_a_stall_after_the_first_answer() {
  status_plan up up down up
  occ_plan '0|ok|' "1|$EXC|" '0|ok|'
  local rc=0
  app_wait_ready 30 2>/dev/null || rc=$?
  eq "$rc" 0 "exit code"
  # good (1), occ fails (0), no answer (0), good (1), good (2)
  eq "$(count "$FAKE_STATE/curl.calls")" 5 "status.php checks"
  eq "$(count "$FAKE_STATE/occ.calls")" 4 "occ status runs only after status.php answered"
}
t_wait_ready_waits_for_a_pending_upgrade_and_a_version() {
  status_plan upgrade upgrade up
  occ_plan '0|ok|'
  local rc=0
  app_wait_ready 30 35.0.1 2>/dev/null || rc=$?
  eq "$rc" 0 "exit code"
  eq "$(count "$FAKE_STATE/curl.calls")" 4 "two checks while the upgrade was pending"
  : >"$FAKE_STATE/curl.calls"
  status_plan up
  rc=0
  app_wait_ready 1 36.0.0 2>"$T/err" || rc=$?
  eq "$rc" 1 "another version never counts"
  has "$(<"$T/err")" '"versionstring":"35.0.1"'
}
t_wait_ready_times_out_with_what_occ_printed() {
  status_plan up
  occ_plan "1|$EXC\\n$DNS|"
  local rc=0 started=$SECONDS
  app_wait_ready 1 2>"$T/err" || rc=$?
  eq "$rc" 1 "exit code"
  has "$(<"$T/err")" "$DNS"
  has "$(<"$T/err")" 'did not answer status.php and occ status twice in a row within 1s'
  ((SECONDS - started <= 5)) || die_t "the 1 s timeout took $((SECONDS - started)) s"
}

# ---- app_pin_bridge_mac -------------------------------------------------------------------------
t_pin_does_nothing_without_the_network() {
  app_pin_bridge_mac 2>"$T/err"
  eq "$APP_BRIDGE_PINNED" 0 "pinned"
  eq "$(<"$T/err")" "" "silent"
  eq "$(<"$FAKE_STATE/podman.calls")" 'network exists nextcloud-network' "podman calls"
}
t_pin_does_nothing_while_no_container_is_attached() {
  touch "$FAKE_STATE/network"
  app_pin_bridge_mac 2>"$T/err"
  eq "$APP_BRIDGE_PINNED" 0 "pinned"
  eq "$(<"$T/err")" "" "silent"
  lacks "$(<"$FAKE_STATE/podman.calls")" unshare "no rootless network namespace may be created"
}
t_pin_sets_the_address_the_bridge_already_has() {
  touch "$FAKE_STATE/network"
  echo 4f2a91c0d1e2 >"$FAKE_STATE/attached"
  echo podman3 >"$FAKE_STATE/bridge"
  echo 02:5e:11:22:33:44 >"$FAKE_STATE/bridge-mac"
  app_pin_bridge_mac 2>"$T/err"
  eq "$APP_BRIDGE_PINNED" 1 "pinned"
  has "$(<"$FAKE_STATE/podman.calls")" 'unshare --rootless-netns /bin/sh -c'
  has "$(<"$FAKE_STATE/ip.calls")" 'link set dev podman3 address 02:5e:11:22:33:44'
  has "$(<"$T/err")" 'nextcloud-network: bridge podman3 keeps the MAC address 02:5e:11:22:33:44'
}
t_pin_failure_is_a_warning_and_the_script_goes_on() {
  touch "$FAKE_STATE/network" "$FAKE_STATE/unshare-fails"
  echo 4f2a91c0d1e2 >"$FAKE_STATE/attached"
  echo podman3 >"$FAKE_STATE/bridge"
  local rc=0
  app_pin_bridge_mac 2>"$T/err" || rc=$?
  eq "$rc" 0 "exit code"
  eq "$APP_BRIDGE_PINNED" 0 "pinned"
  has "$(<"$T/err")" 'WARNING: could not fix the MAC address of bridge podman3'
  has "$(<"$T/err")" 'cannot join the rootless network namespace'
}
t_pin_bridge_missing_in_the_namespace_is_a_warning() {
  touch "$FAKE_STATE/network"
  echo 4f2a91c0d1e2 >"$FAKE_STATE/attached"
  echo podman3 >"$FAKE_STATE/bridge"
  app_pin_bridge_mac 2>"$T/err"
  eq "$APP_BRIDGE_PINNED" 0 "pinned"
  has "$(<"$T/err")" 'WARNING: could not fix the MAC address of bridge podman3'
  lacks "$(<"$FAKE_STATE/ip.calls")" 'link set' "no address without a bridge"
}
t_pin_refuses_a_bridge_name_it_cannot_trust() {
  touch "$FAKE_STATE/network"
  echo 4f2a91c0d1e2 >"$FAKE_STATE/attached"
  echo 'podman3;reboot' >"$FAKE_STATE/bridge"
  app_pin_bridge_mac 2>"$T/err"
  has "$(<"$T/err")" 'cannot read the bridge name of nextcloud-network'
  lacks "$(<"$FAKE_STATE/podman.calls")" unshare
}
t_pin_does_nothing_in_a_dry_run() {
  touch "$FAKE_STATE/network"
  QL_DRY_RUN=1 app_pin_bridge_mac
  eq "$(count "$FAKE_STATE/podman.calls")" 0 "podman calls"
}

# ---- the gateway unit runs the same command at every start ----------------------------------------
gateway_pin_line() { sed -n 's/^ExecStartPre=-//p' "$REPO/quadlet/nextcloud-gateway.container" | grep -F 'pin-bridge-mac'; }
t_gateway_unit_pins_best_effort_with_the_same_script() {
  local line
  line=$(gateway_pin_line) || die_t "no ExecStartPre=- line with pin-bridge-mac in nextcloud-gateway.container"
  line=${line//\$\$/\$} # systemd turns $$ into $
  eval "set -- $line"
  eq "$#" 6 "words: timeout 30 sh -c <outer script> <inner script>"
  eq "$1 $2 $3 $4" '/usr/bin/timeout 30 /bin/sh -c' "a bounded sh"
  eq "$6" "$APP_PIN_MAC_SH" "the script in the rootless network namespace is app.sh's"
  has "$5" '/usr/bin/podman ps -q --filter network=nextcloud-network' "only while a container is attached"
  # shellcheck disable=SC2016 # the text of the unit's command
  has "$5" 'exec /usr/bin/podman unshare --rootless-netns /bin/sh -c "$0" pin-bridge-mac "$br"'
}
t_gateway_unit_command_sets_the_current_address() {
  local line outer
  line=$(gateway_pin_line)
  line=${line//\$\$/\$}
  eval "set -- $line"
  outer=${5//\/usr\/bin\/podman/$FAKE/podman}
  touch "$FAKE_STATE/network"
  echo 4f2a91c0d1e2 >"$FAKE_STATE/attached"
  echo podman9 >"$FAKE_STATE/bridge"
  echo 02:aa:bb:cc:dd:ee >"$FAKE_STATE/bridge-mac"
  local out
  out=$(/bin/sh -c "$outer" "$6") || die_t "the unit's command failed: $out"
  eq "$out" 'bridge podman9 keeps the MAC address 02:aa:bb:cc:dd:ee' "what lands in the journal"
  has "$(<"$FAKE_STATE/ip.calls")" 'link set dev podman9 address 02:aa:bb:cc:dd:ee'
  : >"$FAKE_STATE/attached"
  : >"$FAKE_STATE/ip.calls"
  if /bin/sh -c "$outer" "$6" >/dev/null 2>&1; then die_t "with nothing attached the command must stop before podman unshare"; fi
  eq "$(count "$FAKE_STATE/ip.calls")" 0 "no ip call with nothing attached"
}

# ---- where the helpers are used -------------------------------------------------------------------
# occ calls that discard their output without app_occ_retry, by file: each one is a documented best effort
# (or a probe inside a retried step), never a step that must succeed.
t_no_occ_call_discards_its_output_unretried() {
  local f got want
  got=$(cd "$REPO" && grep -nE '(^|[^_[:alnum:]])app_occ [^|]*[[:space:]]>[[:space:]]*/dev/null' \
    scripts/install.sh scripts/configure-office.sh scripts/upgrade.sh scripts/restore.sh scripts/backup.sh \
    | sed -E 's/^([^:]+):[0-9]+:[[:space:]]*/\1: /')
  want=$(printf '%s\n' \
    'scripts/configure-office.sh: app_occ app:getpath richdocuments >/dev/null 2>&1 && return 0' \
    'scripts/configure-office.sh: app_occ app:disable firstrunwizard >/dev/null 2>&1 || true' \
    'scripts/upgrade.sh: app_occ maintenance:mode --on >/dev/null 2>&1 || ql_warn "could not switch maintenance mode on before the restart; the entrypoint does it too"')
  eq "$got" "$want" "occ calls with discarded output and no retry"
}
t_install_pins_before_it_restarts_and_waits_after() {
  local pin apply wait
  pin=$(grep -n '^app_pin_bridge_mac$' "$REPO/scripts/install.sh" | head -n1 | cut -d: -f1)
  apply=$(grep -n '^ql_apply_units ' "$REPO/scripts/install.sh" | cut -d: -f1)
  wait=$(grep -n '^app_wait_ready ' "$REPO/scripts/install.sh" | cut -d: -f1)
  [[ -n $pin && -n $apply && -n $wait ]] || die_t "pin [$pin], apply [$apply], wait [$wait]"
  ((pin < apply && apply < wait)) || die_t "order: pin $pin, apply $apply, wait $wait"
  lacks "$(sed -n "${apply},\$p" "$REPO/scripts/install.sh")" 'app_wait_status' "after the restarts"
}
t_scripts_that_restart_wait_until_the_app_answers() {
  local f
  for f in restore.sh upgrade.sh backup.sh; do
    grep -q 'app_pin_bridge_mac' "$REPO/scripts/$f" || die_t "$f does not fix the bridge's address"
    grep -q 'app_wait_ready' "$REPO/scripts/$f" || die_t "$f does not wait with app_wait_ready"
    if grep -n 'app_wait_status' "$REPO/scripts/$f"; then die_t "$f still waits on status.php alone"; fi
  done
}

run() {
  local t=$1 log rc
  [[ -z $FILTER || $t == *"$FILTER"* ]] || return 0
  log=$ROOT/$t.log
  (
    set -euo pipefail
    T=$ROOT/$t
    FAKE=$T/bin FAKE_STATE=$T/state
    mkdir -p "$T/home" "$FAKE_STATE"
    : >"$FAKE_STATE/podman.calls"
    : >"$FAKE_STATE/occ.calls"
    : >"$FAKE_STATE/curl.calls"
    : >"$FAKE_STATE/ip.calls"
    make_doubles
    export HOME=$T/home TMPDIR=$T FAKE_STATE PATH="$FAKE:$PATH" QL_LOG_PREFIX=restart-wait QL_POLL_INTERVAL=0.1 QL_ENV_MODE_CHECK=0
    unset QL_DRY_RUN QL_STATE_ROOT QL_QUADLET_DIR QL_CONFIG_ROOT NEXTCLOUD_OCC_RETRY_S
    [[ $(command -v podman) == "$FAKE/podman" && $(command -v curl) == "$FAKE/curl" && $(command -v ip) == "$FAKE/ip" ]] \
      || die_t "the doubles are not first on PATH; refusing to run"
    # shellcheck source=../scripts/lib/quadlet-lib.sh
    . "$REPO/scripts/lib/quadlet-lib.sh"
    # shellcheck source=../scripts/app.sh
    . "$REPO/scripts/app.sh"
    ql_env_load "$REPO/config/nextcloud.env.example"
    "$t"
  ) >"$log" 2>&1
  rc=$?
  if ((rc == 0)); then
    npass=$((npass + 1))
    printf 'ok    %s\n' "$t"
  else
    nfail=$((nfail + 1))
    FAILED+=("$t")
    printf 'FAIL  %s\n' "$t"
    tail -n 25 "$log" | sed 's/^/      | /'
  fi
}

for t in $(declare -F | sed -n 's/^declare -f \(t_.*\)$/\1/p'); do run "$t"; done
printf '\n%d passed, %d failed\n' "$npass" "$nfail"
((nfail == 0)) || { printf 'failed: %s\n' "${FAILED[*]}"; exit 1; }
