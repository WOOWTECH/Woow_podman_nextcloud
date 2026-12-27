#!/bin/sh
# shellcheck shell=sh
# woow-before-starting.sh: applies the settings of ~/.config/nextcloud/nextcloud.env that live in
# Nextcloud's own configuration (config.php), every time the app container starts.
#
# scripts/install.sh installs it as ~/.config/nextcloud/woow-before-starting.sh (mode 0755) and
# nextcloud-app.container mounts it read-only into the image's hook folder
# /docker-entrypoint-hooks.d/before-starting/. The image's entrypoint runs it as www-data after it
# has installed or upgraded Nextcloud and before Apache starts; the values reach it through the
# container environment (EnvironmentFile=). The settings page (scripts/settings.py) changes them in
# the env file and restarts nextcloud-app.service, which runs this hook again.
#
# It never fails the start: the entrypoint stops the container when a hook exits non-zero, and a
# setting that cannot be applied (maintenance mode, Nextcloud not installed yet) must not take
# Nextcloud down. Such a run is logged and skipped; the next start tries again.
#
#   WOOW_DEFAULT_PHONE_REGION   config.php default_phone_region: an ISO 3166-1 alpha-2 country code
#                               (TW, JP, US). Lower case is written in capitals, as the PaaS service
#                               settings do (tw -> TW). Empty or unset: not managed here, whatever
#                               config.php says stays.
occ() { php /var/www/html/occ "$@"; }

# Only the 26 ASCII letters are mapped (listed, not a range: no locale decides what a letter is).
region=$(printf '%s' "${WOOW_DEFAULT_PHONE_REGION:-}" | tr abcdefghijklmnopqrstuvwxyz ABCDEFGHIJKLMNOPQRSTUVWXYZ)
case $region in
  '') ;;
  *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ]* | ? | ???*)
    echo "woow-settings: WOOW_DEFAULT_PHONE_REGION must be two letters (for example TW); ignored"
    ;;
  *)
    current=$(occ config:system:get default_phone_region 2>/dev/null) || current=''
    if [ "$current" = "$region" ]; then
      echo "woow-settings: default_phone_region is $region"
    elif occ config:system:set default_phone_region --value="$region" >/dev/null 2>&1; then
      echo "woow-settings: default_phone_region set to $region"
    else
      echo "woow-settings: could not set default_phone_region (occ failed); Nextcloud starts anyway"
    fi
    ;;
esac
exit 0
