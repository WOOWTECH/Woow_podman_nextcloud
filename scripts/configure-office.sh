#!/usr/bin/env bash
# Install the persistent richdocuments app and connect it to same-origin Collabora.
# Every occ call is retried within NEXTCLOUD_OCC_RETRY_S seconds (180; scripts/app.sh,
# app_occ_retry): right after a restart the app can stall for up to a minute, and a call that
# still fails stops the script with occ's own output.
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
. "$REPO/scripts/lib/quadlet-lib.sh"
. "$REPO/scripts/app.sh"
ql_env_load "$ENV_FILE"
app_wait_status 900 || ql_die "Nextcloud is not ready for Office configuration"

discovery_url="$(app_base_url)/hosting/discovery"
ready=0
for ((attempt=0; attempt<120; attempt++)); do
  discovery=$(curl -fsS -m 10 "$discovery_url" 2>/dev/null || true)
  if [[ $discovery == *'<wopi-discovery'* ]]; then ready=1; break; fi
  sleep 5
done
((ready)) || ql_die "Collabora discovery did not become ready at $discovery_url"

# occ_ok <occ args...>: must succeed (retried), output discarded
occ_ok() { app_occ_retry "$OCC_RETRY_S" "$@" >/dev/null || ql_die "occ $1 failed (what it printed is above)"; }
# richdocuments_present: app:getpath fails while the app is missing, but also while occ cannot start at
# all, so the install is part of the retried step and only runs when getpath failed.
richdocuments_present() {
  app_occ app:getpath richdocuments >/dev/null 2>&1 && return 0
  app_occ app:install richdocuments
}
app_retry "$OCC_RETRY_S" 'occ app:install richdocuments' richdocuments_present \
  || ql_die "occ app:install richdocuments failed (what it printed is above)"
occ_ok app:enable richdocuments
public_url=$(ql_env_get NEXTCLOUD_PUBLIC_URL)
# Office is on a private bridge; Nextcloud must permit fetching its discovery URL.
occ_ok config:system:set allow_local_remote_servers --type boolean --value true
occ_ok config:app:set richdocuments wopi_url --value http://nextcloud-office:9980
occ_ok richdocuments:activate-config
occ_ok config:app:set richdocuments public_wopi_url --value "$public_url"
occ_ok config:app:set richdocuments wopi_callback_url --value "$public_url"
occ_ok config:system:set overwrite.cli.url --value "$public_url"
occ_ok config:system:set default_phone_region --value "$(ql_env_get DEFAULT_PHONE_REGION TW)"
occ_ok config:system:set maintenance_window_start --type integer --value 1
occ_ok config:app:set password_policy minLength --value 7
app_occ app:disable firstrunwizard >/dev/null 2>&1 || true
ql_info "Office is configured for $public_url"
