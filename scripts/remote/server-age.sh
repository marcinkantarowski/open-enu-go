#!/usr/bin/env bash
# =============================================================================
#  The pinned age on a server, for post-quantum backup keys (scripts/lib/age.sh).
# =============================================================================
#  `buildprod` runs this. On its own (`make server-age`) it is for a server that
#  already runs: do it before BACKUP_AGE_PUBKEY there becomes an age1pq1... key.
#  Older keys keep working with it. Does nothing when age is new enough.
#
#  Usage: server-age.sh HOST
# =============================================================================
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$HERE/../lib/log.sh"; . "$HERE/../lib/age.sh"

HOST="${1:-}"
[ -n "$HOST" ] || die "usage: server-age.sh HOST" "example: make server-age HOST=deploy@203.0.113.42"
REMOTE() { ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" "$@"; }

HAVE="$(REMOTE "age --version 2>/dev/null || true")" || die "cannot reach $HOST over ssh"
if age_pq_capable "$HAVE"; then
  log_skip "age $HAVE already installed (post-quantum keys work)"
  exit 0
fi
REMOTE "$(age_install_script)" || die "installing age $AGE_VERSION on $HOST failed" \
  "it needs root (passwordless sudo) and github.com from the server; the archive is checked against scripts/lib/age.sh"
# Asked again: an older age earlier on PATH would still be the one backup.sh runs.
HAVE="$(REMOTE "age --version 2>/dev/null || true")"
age_pq_capable "$HAVE" || die "age $AGE_VERSION is installed but $HOST still runs ${HAVE:-none}" \
  "which one comes first:  ssh $HOST 'which -a age'"
log_ok "age $HAVE installed (checksum verified)"
