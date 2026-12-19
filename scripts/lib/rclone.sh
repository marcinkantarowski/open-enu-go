# shellcheck shell=bash
# =============================================================================
#  The backup's rclone remotes, defined from .env - no `rclone config` needed.
# =============================================================================
#  rclone reads a remote from RCLONE_CONFIG_<NAME>_* variables as readily as
#  from its config file. Building it from .env keeps the keys in one place -
#  the file the backup already carries, encrypted - and a key changed there is
#  the key used tonight, with nothing else to remember.
#
#    backup:   BACKUP_S3_*      BACKUP_REMOTE defaults to backup:<bucket>/nightly
#    offsite:  OFFSITE_S3_*     OFFSITE_REMOTE is offsite:<bucket>/nightly - the
#              second copy, with another provider; optional
#
#  A BACKUP_REMOTE that is set wins, so BACKUP_S3_* can sit in .env before the
#  switch: emptying BACKUP_REMOTE is what moves the backups to the bucket.
#
#  `nightly` is the prefix each bucket's lifecycle rule expires
#  (.ai/platform/docs/deployment.md, Backups). Every run goes there, pre-deploy
#  ones included: an object outside the prefix would stay for ever.
#
#  Call rclone_env after .env has been sourced with `set -a`.
# =============================================================================

rclone_env() {
  OFFSITE_REMOTE=""
  if [ -n "${OFFSITE_S3_ENDPOINT:-}" ] && [ -n "${OFFSITE_S3_BUCKET:-}" ]; then
    local provider=Other
    case "$OFFSITE_S3_ENDPOINT" in *.amazonaws.com|*.amazonaws.com/) provider=AWS ;; esac
    export RCLONE_CONFIG_OFFSITE_TYPE=s3 RCLONE_CONFIG_OFFSITE_PROVIDER="$provider" \
      RCLONE_CONFIG_OFFSITE_ENDPOINT="$OFFSITE_S3_ENDPOINT" \
      RCLONE_CONFIG_OFFSITE_REGION="${OFFSITE_S3_REGION:-}" \
      RCLONE_CONFIG_OFFSITE_ACCESS_KEY_ID="${OFFSITE_S3_ACCESS_KEY:-}" \
      RCLONE_CONFIG_OFFSITE_SECRET_ACCESS_KEY="${OFFSITE_S3_SECRET_KEY:-}" \
      RCLONE_CONFIG_OFFSITE_NO_CHECK_BUCKET=true
    OFFSITE_REMOTE="offsite:${OFFSITE_S3_BUCKET}/nightly"
  fi
  export OFFSITE_REMOTE
  [ -n "${BACKUP_S3_ENDPOINT:-}" ] || return 0
  # NO_CHECK_BUCKET: the backup user may not create buckets, and rclone would
  # otherwise try to before the first upload.
  export RCLONE_CONFIG_BACKUP_TYPE=s3 RCLONE_CONFIG_BACKUP_PROVIDER=Other \
    RCLONE_CONFIG_BACKUP_ENDPOINT="$BACKUP_S3_ENDPOINT" \
    RCLONE_CONFIG_BACKUP_REGION="${BACKUP_S3_REGION:-}" \
    RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID="${BACKUP_S3_ACCESS_KEY:-}" \
    RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY="${BACKUP_S3_SECRET_KEY:-}" \
    RCLONE_CONFIG_BACKUP_NO_CHECK_BUCKET=true
  if [ -z "${BACKUP_REMOTE:-}" ] && [ -n "${BACKUP_S3_BUCKET:-}" ]; then
    export BACKUP_REMOTE="backup:${BACKUP_S3_BUCKET}/nightly"
  fi
}

# backup_expires_itself -> 0 when the bucket's lifecycle rule is the retention.
# Deleting there as well would only hide the copies the rule still keeps.
backup_expires_itself() { case "${BACKUP_REMOTE:-}" in backup:*) return 0 ;; *) return 1 ;; esac; }

# ── the version on the server ───────────────────────────────────────────────
#  Ubuntu's rclone (1.60.1 on 26.04) sends `x-amz-acl: private` with every
#  upload and cannot be told not to. A backup user that may not touch ACLs is
#  then refused with 403. Newer ones send the header only when asked, so the
#  server gets the official release, checksummed here. To move to a newer one:
#  the version and both sums from its SHA256SUMS, nothing else.
RCLONE_VERSION=1.76.1
RCLONE_SHA256_AMD64=4518e2fe43af85d241153f03e85e0fc16f52d89c07425fc500cfa23b8b59d108
RCLONE_SHA256_ARM64=9265560cfed1f2aad3f1db645cc807df1d635e7d0db276343f1f5d3dd94b9163

# rclone_sends_no_acl "<output of rclone version>" -> 0 for 1.62 or newer
rclone_sends_no_acl() {
  local v major minor
  v="$(sed -n '1s/^rclone v//p' <<<"$1")"
  major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
  case "$major$minor" in *[!0-9]*|"") return 1 ;; esac
  [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 62 ]; }
}

# rclone_install_script -> a script for the SERVER that puts the pinned rclone in
# /usr/local/bin, ahead of the distribution's. Only the binary is taken from the
# package: installing it would fight apt over /usr/bin/rclone.
rclone_install_script() {
  cat <<EOF
set -e
SUDO=\$([ \$(id -u) -eq 0 ] && echo '' || echo sudo)
case \$(uname -m) in
  x86_64)        ARCH=amd64; SUM=$RCLONE_SHA256_AMD64 ;;
  aarch64|arm64) ARCH=arm64; SUM=$RCLONE_SHA256_ARM64 ;;
  *) echo "no pinned rclone for \$(uname -m)" >&2; exit 1 ;;
esac
TMP=\$(mktemp -d)
trap 'rm -rf "\$TMP"' EXIT
curl -fsSL --max-time 300 -o "\$TMP/rclone.deb" \\
  "https://github.com/rclone/rclone/releases/download/v$RCLONE_VERSION/rclone-v$RCLONE_VERSION-linux-\$ARCH.deb"
echo "\$SUM  \$TMP/rclone.deb" | sha256sum -c --quiet
dpkg-deb -x "\$TMP/rclone.deb" "\$TMP/x"
\$SUDO install -m 0755 "\$TMP/x/usr/bin/rclone" /usr/local/bin/
EOF
}
