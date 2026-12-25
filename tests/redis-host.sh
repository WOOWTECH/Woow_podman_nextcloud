#!/usr/bin/env bash
# tests/redis-host.sh: tests/smoke.sh accepts the Redis host as the image reports it (bare bridge name or tcp://),
# and nothing else. Static: no Podman, no Nextcloud.
# shellcheck source-path=SCRIPTDIR
set -euo pipefail
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
# shellcheck source=../scripts/lib/quadlet-lib.sh
. "$REPO/scripts/lib/quadlet-lib.sh"
# shellcheck source=../scripts/app.sh
. "$REPO/scripts/app.sh"
fail=0
for v in nextcloud-redis tcp://nextcloud-redis; do
  if app_redis_host_ok "$v"; then echo "ok   accepts $v"; else echo "FAIL refuses $v"; fail=1; fi
done
for v in '' tls://nextcloud-redis unix://nextcloud-redis tcp://other-redis nextcloud-redis:6379 tcp://nextcloud-redis/ \
  /run/redis.sock 'tcp://nextcloud-redis ' TCP://nextcloud-redis; do
  if app_redis_host_ok "$v"; then echo "FAIL accepts '$v'"; fail=1; else echo "ok   refuses '$v'"; fi
done
exit "$fail"
