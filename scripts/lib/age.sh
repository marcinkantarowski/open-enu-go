# shellcheck shell=bash
# =============================================================================
#  age, pinned - so a backup can be encrypted to a post-quantum key.
# =============================================================================
#  `age-keygen` makes a post-quantum hybrid key (ML-KEM-768 + X25519, age1pq1...)
#  by default since age 1.3. Ubuntu's package is older (1.2.1 on 26.04) and
#  cannot encrypt to one, so the nightly backup would fail on the first night.
#
#  Post-quantum matters here more than anywhere: the dump and the secrets bundle
#  (APP_ENCRYPTION_KEY, which opens every encrypted column) leave the server
#  under a public-key cipher. Ciphertext copied out today can be kept until a
#  quantum computer exists.
#
#  So the server gets the official release, checksummed here. To move to a newer
#  one: the version and both sums from the release page (or the GitHub API's
#  asset "digest"), nothing else.
# =============================================================================

AGE_VERSION=1.4.0
AGE_SHA256_AMD64=63d2f666efd5456eff86c956449ecb322f2b6eb6c5a5af4714ebb318650867cd
AGE_SHA256_ARM64=2d6f8a8c3eb30f365103993601a71fce71e57eeccf6a4c43c42192f899eab436

# age_pq_capable "<output of age --version>" -> 0 when it can use age1pq1 keys
age_pq_capable() {
  local v="${1#v}" major minor
  major="${v%%.*}"; minor="${v#*.}"; minor="${minor%%.*}"
  case "$major$minor" in *[!0-9]*|"") return 1 ;; esac
  [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 3 ]; }
}

# age_key_is_pq "<recipient or identity>" -> 0 for a post-quantum one
age_key_is_pq() {
  case "$1" in age1pq1*|AGE-SECRET-KEY-PQ-*) return 0 ;; *) return 1 ;; esac
}

# age_install_script -> a script for the SERVER that installs the pinned age to
# /usr/local/bin (ahead of /usr/bin on every PATH, systemd's included). Refuses
# an archive whose checksum differs: a release binary is code that will read
# the backups' plaintext.
age_install_script() {
  cat <<EOF
set -e
SUDO=\$([ \$(id -u) -eq 0 ] && echo '' || echo sudo)
case \$(uname -m) in
  x86_64)        ARCH=amd64; SUM=$AGE_SHA256_AMD64 ;;
  aarch64|arm64) ARCH=arm64; SUM=$AGE_SHA256_ARM64 ;;
  *) echo "no pinned age for \$(uname -m)" >&2; exit 1 ;;
esac
TMP=\$(mktemp -d)
trap 'rm -rf "\$TMP"' EXIT
curl -fsSL --max-time 120 -o "\$TMP/age.tar.gz" \\
  "https://github.com/FiloSottile/age/releases/download/v$AGE_VERSION/age-v$AGE_VERSION-linux-\$ARCH.tar.gz"
echo "\$SUM  \$TMP/age.tar.gz" | sha256sum -c --quiet
tar -xzf "\$TMP/age.tar.gz" -C "\$TMP"
\$SUDO install -m 0755 "\$TMP/age/age" "\$TMP/age/age-keygen" /usr/local/bin/
EOF
}
