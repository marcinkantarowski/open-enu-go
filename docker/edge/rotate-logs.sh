#!/usr/bin/env bash
# =============================================================================
#  Rotate the edge's access log - daily, from the deploy user's crontab.
# =============================================================================
#  Traefik never rotates its access log. `edge.sh up` copies this script to
#  ${EDGE_HOME} on a server and installs the cron line, so it outlives the
#  checkout it came from, like everything else the edge uses, and two stacks on
#  one host share one copy.
#
#  Keeps KEEP_DAYS days of access-<date>.log.gz next to the live log. They hold
#  visitors' IP addresses: the privacy policy has to name the same period.
# =============================================================================
set -euo pipefail

KEEP_DAYS="${KEEP_DAYS:-90}"
EDGE="${EDGE:-enu-edge}"
cd "$(dirname "${BASH_SOURCE[0]}")/logs"

if [ -s access.log ]; then
  mv access.log "access-$(date +%Y-%m-%d-%H%M%S).log"
fi

# USR1: reopen the log file. Until then Traefik writes to the renamed one, so
# nothing is compressed before it. If this fails the script stops here and the
# next run compresses what was left.
docker kill --signal=USR1 "$EDGE" >/dev/null
sleep 2

for f in access-*.log; do
  [ -e "$f" ] || continue
  # Traefik writes as root: the file is readable but not ours, hence a new file
  # instead of gzip in place.
  nice gzip -c "$f" > "$f.gz.tmp"
  mv "$f.gz.tmp" "$f.gz"
  rm -f "$f"
  echo "$(date '+%F %T') $f.gz $(du -h "$f.gz" | cut -f1)"
done

find . -maxdepth 1 -name 'access-*.log.gz' -mtime "+$KEEP_DAYS" -delete
