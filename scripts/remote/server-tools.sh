#!/usr/bin/env bash
# =============================================================================
#  The pinned age and rclone on a server (scripts/lib/age.sh, lib/rclone.sh).
# =============================================================================
#  The distribution's age cannot encrypt to a post-quantum key, and its rclone
#  is refused by a bucket whose user may not touch ACLs. `buildprod` runs this.
#  On its own (`make server-tools`) it is for a server that already runs: do it
#  before its backups move to BACKUP_S3_*. Older keys and other remotes keep
#  working. Does nothing for a tool that is new enough.
#
#  Usage: server-tools.sh HOST
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/age.sh"; . "$HERE/../lib/rclone.sh"

HOST="${1:-}"
[ -n "$HOST" ] || die "usage: server-tools.sh HOST" "example: make server-tools HOST=deploy@203.0.113.42"
REMOTE() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" "$@"; }

# ensure <name> <version command> <check> <pinned version> <install script>
# Asked again after the install: an older one earlier on PATH would still be
# what backup.sh runs.
ensure() {
  local name="$1" ask="$2 2>/dev/null || true" check="$3" pinned="$4" script="$5" have
  have="$(REMOTE "$ask")" || die "cannot reach $HOST over ssh"
  if "$check" "$have"; then log_skip "$name is new enough (${have%%$'\n'*})"; return 0; fi
  REMOTE "$script" || die "installing $name $pinned on $HOST failed" \
    "it needs root (passwordless sudo) and github.com from the server; the download is checked against the sum in scripts/lib/$name.sh"
  have="$(REMOTE "$ask")"
  "$check" "$have" || die "$name $pinned is installed but $HOST still runs ${have%%$'\n'*}" \
    "which one comes first:  ssh $HOST 'which -a $name'"
  log_ok "$name $pinned installed (checksum verified)"
}

ensure age "age --version" age_pq_capable "$AGE_VERSION" "$(age_install_script)"
ensure rclone "rclone version" rclone_sends_no_acl "$RCLONE_VERSION" "$(rclone_install_script)"
