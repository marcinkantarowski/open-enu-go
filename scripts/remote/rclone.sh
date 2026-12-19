#!/usr/bin/env bash
# =============================================================================
#  rclone with the backup remote this stage's .env defines (scripts/lib/rclone.sh).
#  Runs ON the server, from any directory; the remote scripts call it over ssh.
#
#    rclone.sh lsf backup:bucket/nightly/   any rclone command
#    rclone.sh --backup-remote              BACKUP_REMOTE, as resolved
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
set -a
# shellcheck source=/dev/null
. "$ROOT/.env"
set +a
. "$HERE/../lib/rclone.sh"
rclone_env

[ "${1:-}" != --backup-remote ] || { printf '%s\n' "${BACKUP_REMOTE:-}"; exit 0; }
exec rclone "$@"
