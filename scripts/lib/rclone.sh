# shellcheck shell=bash
# =============================================================================
#  The backup's rclone remote, defined from .env - no `rclone config` needed.
# =============================================================================
#  rclone reads a remote from RCLONE_CONFIG_<NAME>_* variables as readily as
#  from its config file. Building it from .env keeps the keys in one place -
#  the file the backup already carries, encrypted - and a key changed there is
#  the key used tonight, with nothing else to remember.
#
#    backup:   BACKUP_S3_*      BACKUP_REMOTE defaults to backup:<bucket>/nightly
#
#  A BACKUP_REMOTE that is set wins, so BACKUP_S3_* can sit in .env before the
#  switch: emptying BACKUP_REMOTE is what moves the backups to the bucket.
#
#  `nightly` is the prefix the bucket's lifecycle rule expires
#  (.ai/platform/docs/deployment.md, Backups). Every run goes there, pre-deploy
#  ones included: an object outside the prefix would stay for ever.
#
#  Call rclone_env after .env has been sourced with `set -a`.
# =============================================================================

rclone_env() {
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
