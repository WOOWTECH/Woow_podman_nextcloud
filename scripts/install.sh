#!/usr/bin/env bash
# scripts/install.sh: install or update Nextcloud as rootless Quadlet units (podman 4.9.3,
# systemd --user, linger). Idempotent: a re-run with nothing changed restarts nothing.
#
#   scripts/install.sh [--db-password-file F] [--admin-password-file F] [--no-start]
#                      [--no-smoke] [--smoke-timeout S] [--dry-run]
#
#   --db-password-file F      first install only: the PostgreSQL password comes from F
#   --admin-password-file F   first install only: the Nextcloud admin password comes from F
#   --no-start                install the files and daemon-reload only
#   --no-smoke                skip tests/smoke.sh at the end
#   --smoke-timeout S         seconds to wait for Nextcloud (default 900: the entrypoint
#                             rsyncs the release and may run occ upgrade)
#   --dry-run                 render and validate, report what would change; change nothing
#
# Once Nextcloud is up, it ensures cron background jobs, pgvector, missing indices and
# Collabora Office are configured. These steps are safe to repeat after an interrupted run.
# Before it restarts anything it fixes the MAC address of the stack's bridge (scripts/app.sh,
# app_pin_bridge_mac); after a restart it waits until the app answers again, and an occ call
# that still fails after NEXTCLOUD_OCC_RETRY_S seconds (180) stops it with occ's own output.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=app.sh
. "$REPO/scripts/app.sh"

db_pw_file='' admin_pw_file='' no_start=0 no_smoke=0 smoke_timeout=900
while (($#)); do
  case $1 in
    --db-password-file) db_pw_file=${2:?--db-password-file needs a file}; shift ;;
    --admin-password-file) admin_pw_file=${2:?--admin-password-file needs a file}; shift ;;
    --no-start) no_start=1 ;;
    --no-smoke) no_smoke=1 ;;
    --smoke-timeout) smoke_timeout=${2:?--smoke-timeout needs seconds}; shift ;;
    --dry-run) export QL_DRY_RUN=1 ;;
    -h | --help) sed -n '2,20p' "$0"; exit 0 ;;
    *) ql_die "unknown option $1 (see --help)" ;;
  esac
  shift
done
dry=${QL_DRY_RUN:-0}

# ---- 1. host preflight ----------------------------------------------------------------------
ql_preflight "$PODMAN_MIN"
ql_enable_linger
ql_lock "$APP"

# ---- 2. per-host settings (D2: values come from the env file, never from the repo) ---------
ql_env_ensure "$ENV_EXAMPLE" "$ENV_FILE"
render_env=$ENV_FILE
if [[ ! -f $ENV_FILE ]]; then
  render_env=$ENV_EXAMPLE # --dry-run on a fresh host: render the defaults
elif [[ $QL_ENV_CREATED == 1 ]]; then
  ql_info "review $ENV_FILE (data paths, NEXTCLOUD_PUBLIC_URL, Collabora settings and trusted domains), then run $0 again"
  exit 0
fi
ql_env_load "$render_env"
app_validate_env
html_dir=$(app_dir HOST_HTML_DIR)

# ---- 3. legacy guards (Quadlet's `podman run --replace` would delete a same-named container)
for u in "${LEGACY_UNITS[@]}"; do
  if systemctl --user is-active --quiet "$u" 2>/dev/null; then
    ql_die "legacy unit $u is running; migrate this host with scripts/migrate-legacy.sh"
  fi
done
mapfile -t containers < <(app_containers)
for c in "${containers[@]}"; do ql_check_container_collision "${c%%:*}" "${c#*:}"; done
# The legacy deployment also had a cron container; it must not keep running cron.php.
if podman container exists nextcloud-cron && [[ $(podman inspect --format '{{.State.Running}}' nextcloud-cron) == true ]]; then
  ql_die "the legacy container nextcloud-cron is still running; the systemd timer replaces it (use scripts/migrate-legacy.sh)"
fi
for k in "${DATA_DIR_KEYS[@]}"; do ql_check_path_mounted "$(app_dir "$k")" "${containers[@]%%:*}"; done

# ---- 4. stage, render, validate -----------------------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/$APP-install.XXXXXX")
ql_cleanup work rm -rf "$WORK"
app_render "$WORK" "$render_env"
for f in "$WORK/out"/*; do
  u=$(ql_unit_for "$f")
  [[ -z $u ]] || ql_check_unit_shadow "$u" "$APP"
done

# Fresh install or an adopted one? (config/config.php belongs to a container subuid.)
fresh=0
if [[ $dry != 1 ]] && ! podman unshare test -f "$html_dir/config/config.php"; then fresh=1; fi

# ---- 5. data directories, images and secrets before any unit changes -----------------------
if [[ $dry != 1 ]]; then
  for k in "${DATA_DIR_KEYS[@]}"; do app_ensure_dir "$(app_dir "$k")"; done
  "$REPO/scripts/build-app.sh"
fi
ql_pull_images "$WORK/out"
if [[ -n $db_pw_file ]]; then
  [[ -r $db_pw_file ]] || ql_die "cannot read $db_pw_file"
  # shellcheck disable=SC2034 # read by ql_secret_ensure through env:DB_PASSWORD_FROM_FILE
  DB_PASSWORD_FROM_FILE=$(<"$db_pw_file")
  ql_secret_ensure "$SECRET_DB" env:DB_PASSWORD_FROM_FILE
  unset DB_PASSWORD_FROM_FILE
else
  ql_secret_ensure "$SECRET_DB" random:32
fi
if [[ -n $admin_pw_file ]]; then
  [[ -r $admin_pw_file ]] || ql_die "cannot read $admin_pw_file"
  # shellcheck disable=SC2034 # read by ql_secret_ensure through env:ADMIN_PASSWORD_FROM_FILE
  ADMIN_PASSWORD_FROM_FILE=$(<"$admin_pw_file")
  ql_secret_ensure "$SECRET_ADMIN" env:ADMIN_PASSWORD_FROM_FILE
  unset ADMIN_PASSWORD_FROM_FILE
else
  ql_secret_ensure "$SECRET_ADMIN" random:24
fi
ql_secret_ensure "$SECRET_OFFICE" random:24

# ---- 6. install changed files, then start / restart only what changed ---------------------
changed=$(ql_install_files "$WORK/out" "$APP")
[[ -z $changed ]] || ql_info "changed: $(tr '\n' ' ' <<<"$changed")"
app_gateway_config
[[ $render_env != "$ENV_FILE" ]] || app_env_mark_if_changed
if [[ $dry == 1 ]]; then
  ql_info "dry-run complete; nothing was changed"
  exit 0
fi
mapfile -t units < <(app_units)
if ((no_start)); then
  systemctl --user daemon-reload
  ql_info "installed; not started (--no-start). Start with: systemctl --user start $TARGET"
  exit 0
fi
# A container that joins or leaves nextcloud-network can move the bridge to another MAC address,
# and the app then answers nothing for up to a minute (app_pin_bridge_mac): fix the address
# before anything restarts.
app_pin_bridge_mac
# Podman reset can remove the bridge while its generated systemd unit still says active.
# Recreate it before starting containers, using the installed Quadlet source.
if systemctl --user is-active --quiet nextcloud-network.service && ! podman network exists nextcloud-network; then
  systemctl --user daemon-reload
  systemctl --user restart nextcloud-network.service
fi
ql_apply_units "$APP" "${units[@]}"
app_env_record
((APP_BRIDGE_PINNED)) || app_pin_bridge_mac # a bridge this start created

# ---- 7. configure Nextcloud after it is ready. These operations are idempotent, so a
# failed first run can be resumed without leaving cron or vector unconfigured. After a
# restart the app is waited for until it answers again, and every occ call is retried within
# OCC_RETRY_S: a call that still fails stops the script with occ's own output, never silently.
((!fresh)) || ql_info "first install: admin user $(ql_env_get NEXTCLOUD_ADMIN_USER admin); password: podman secret inspect --showsecret $SECRET_ADMIN"
app_wait_ready "$smoke_timeout" || ql_die "Nextcloud did not finish its setup or does not answer; see: journalctl --user -u nextcloud-app.service -n 100"
app_occ_retry "$OCC_RETRY_S" background:cron >/dev/null || ql_die "occ background:cron failed (what it printed is above)"
podman exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -q -c 'CREATE EXTENSION IF NOT EXISTS vector' >/dev/null \
  || ql_die "could not create the vector extension in the $DB_NAME database (psql's error is above)"
app_occ_retry "$OCC_RETRY_S" db:add-missing-indices >/dev/null || ql_die "occ db:add-missing-indices failed (what it printed is above)"
"$REPO/scripts/configure-office.sh" || ql_die "scripts/configure-office.sh failed (its messages are above)"

# ---- 8. smoke ------------------------------------------------------------------------------
if ((no_smoke)); then
  ql_info "$APP is installed and started (smoke test skipped)"
  exit 0
fi
"$REPO/tests/smoke.sh" --timeout "$smoke_timeout" || ql_die "smoke test failed; see: journalctl --user -u nextcloud-app.service -n 100"
ql_info "$APP is installed and healthy at $(app_base_url)/"
