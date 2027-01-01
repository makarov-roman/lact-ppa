#!/bin/bash
# Validates, signs, and uploads the source packages in build/ via SFTP, used by the GitHub workflow
# Usage: TARGET=release|git PPA=owner/name GPG_KEY=... GPG_PASSPHRASE=... GPG_FINGERPRINT=... LAUNCHPAD_SSH_USER=... LAUNCHPAD_SSH_KEY=... ./upload.sh
set -euo pipefail
shopt -s nullglob
umask 077

case "${TARGET:-}" in
  release)
    PKG=lact
    OTHER_PKG=lact-git
    VER_RE='^[0-9]+(\.[0-9]+)+$'
    ;;
  git)
    PKG=lact-git
    OTHER_PKG=lact
    VER_RE='^[0-9]+(\.[0-9]+)+\+git[0-9]{12}\.[0-9a-f]{7}$'
    ;;
  *)
    echo "Invalid TARGET: ${TARGET:-}" >&2
    exit 1
    ;;
esac

[[ "${PPA:-}" =~ ^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$ ]] || { echo "Invalid PPA" >&2; exit 1; }
[[ "${GPG_FINGERPRINT:-}" =~ ^[0-9A-Fa-f]{40}$ ]] || { echo "Invalid GPG_FINGERPRINT" >&2; exit 1; }
[[ "${LAUNCHPAD_SSH_USER:-}" =~ ^[a-z0-9][a-z0-9.+-]*$ ]] || { echo "Invalid LAUNCHPAD_SSH_USER" >&2; exit 1; }
GPG_FINGERPRINT=${GPG_FINGERPRINT^^}

ROOT=$(dirname "$(realpath "$0")")
cd "$ROOT"

# shellcheck source=config.env
source "$ROOT/config.env"
read -ra SERIES <<< "$SERIES"
[[ "$RUST_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Invalid RUST_VERSION" >&2; exit 1; }

[ -w /dev/shm ] && WORKDIR=$(mktemp -d /dev/shm/lact-upload.XXXXXX) || WORKDIR=$(mktemp -d)
cleanup() {
  gpgconf --kill gpg-agent 2>/dev/null || true
  [ -n "${SSH_AGENT_PID:-}" ] && ssh-agent -k >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Validate source package artifacts before touching secrets
[ -d build ] || { echo "Missing build/ directory" >&2; exit 1; }
[ -z "$(find build -type l)" ] || { echo "Symlinks not allowed in build/" >&2; exit 1; }

VER_DIRS=(build/*)
[ ${#VER_DIRS[@]} -eq 1 ] && [ -d "${VER_DIRS[0]}" ] || { echo "Expected exactly one version dir in build/" >&2; exit 1; }
VER_DIR=${VER_DIRS[0]}
VER_NAME=${VER_DIR#build/}
[[ "$VER_NAME" =~ $VER_RE ]] || { echo "Invalid version dir for $PKG: $VER_NAME" >&2; exit 1; }
[ -z "$(find "$VER_DIR" -mindepth 1 -not -type f)" ] || { echo "Only regular files allowed in $VER_DIR" >&2; exit 1; }

for f in "$VER_DIR"/*; do
  base=${f##*/}
  [[ "$base" =~ ^${PKG}_[0-9A-Za-z.+~-]+(\.orig\.tar\.gz|\.orig-vendor\.tar\.xz|\.debian\.tar\.xz|\.dsc|_source\.buildinfo|_source\.changes)$ ]] || {
    echo "Unexpected file in $VER_DIR: $base" >&2
    exit 1
  }
done

CHANGES=("$VER_DIR"/*_source.changes)
[ ${#CHANGES[@]} -gt 0 ] || { echo "No *_source.changes found in $VER_DIR" >&2; exit 1; }

cp -r --no-dereference "$ROOT/debian" "$WORKDIR/expected-debian"
sed -i -e "s/@RUST_VERSION@/$RUST_VERSION/g" -e "s/@PKG@/$PKG/g" -e "s/@OTHER_PKG@/$OTHER_PKG/g" \
  "$WORKDIR/expected-debian/control" "$WORKDIR/expected-debian/rules"
if [ "$PKG" = lact-git ]; then
  sed -i 's/^@GIT_ONLY@//' "$WORKDIR/expected-debian/control"
else
  sed -i '/^@GIT_ONLY@/d' "$WORKDIR/expected-debian/control"
fi

verify_sha256() {
  local meta=$1
  local list
  list=$(awk '/^Checksums-Sha256:/{s=1;next} /^[^ ]/{s=0} s && NF==3 {print $1 "  " $3}' "$meta")
  [ -n "$list" ] || { echo "Missing Checksums-Sha256 in $meta" >&2; exit 1; }
  (cd "$VER_DIR" && sha256sum -c - <<< "$list" >/dev/null)
}

for changes in "${CHANGES[@]}"; do
  [ "$(sed -n 's/^Source: //p' "$changes")" = "$PKG" ] || { echo "Unexpected Source in $changes" >&2; exit 1; }
  [ "$(sed -n 's/^Architecture: //p' "$changes")" = "source" ] || { echo "Unexpected Architecture in $changes" >&2; exit 1; }
  dist=$(sed -n 's/^Distribution: //p' "$changes")
  ver=$(sed -n 's/^Version: //p' "$changes")

  ubuntu_ver=
  for s in "${SERIES[@]}"; do
    [ "${s#*:}" = "$dist" ] && ubuntu_ver=${s%:*}
  done
  [ -n "$ubuntu_ver" ] || { echo "Unexpected Distribution in $changes: $dist" >&2; exit 1; }

  # Verify exact <VER_NAME>-<rev>~ubuntu<ubuntu_ver>.1 format
  prefix="${VER_NAME}-"
  suffix="~ubuntu${ubuntu_ver}.1"
  [[ "$ver" == "$prefix"*"$suffix" ]] || { echo "Version mismatch in $changes: $ver" >&2; exit 1; }
  rev=${ver#"$prefix"}
  rev=${rev%"$suffix"}
  [[ "$rev" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid revision in $changes: $rev" >&2; exit 1; }

  verify_sha256 "$changes"
  awk '/^Checksums-Sha256:/{s=1;next} /^[^ ]/{s=0} s && NF==3 {print $3}' "$changes" | grep -qxF "${PKG}_${ver}.dsc" || {
    echo "Missing ${PKG}_${ver}.dsc in $changes Checksums-Sha256" >&2
    exit 1
  }

  dsc="$VER_DIR/${PKG}_${ver}.dsc"
  [ -f "$dsc" ] || { echo "Missing $dsc" >&2; exit 1; }
  [ "$(sed -n 's/^Source: //p' "$dsc")" = "$PKG" ] || { echo "Unexpected Source in $dsc" >&2; exit 1; }
  [ "$(sed -n 's/^Binary: //p' "$dsc")" = "$PKG" ] || { echo "Unexpected Binary in $dsc" >&2; exit 1; }
  [ "$(sed -n 's/^Version: //p' "$dsc")" = "$ver" ] || { echo "Unexpected Version in $dsc" >&2; exit 1; }
  verify_sha256 "$dsc"
  awk '/^Checksums-Sha256:/{s=1;next} /^[^ ]/{s=0} s && NF==3 {print $3}' "$dsc" | grep -qxF "${PKG}_${ver}.debian.tar.xz" || {
    echo "Missing ${PKG}_${ver}.debian.tar.xz in $dsc Checksums-Sha256" >&2
    exit 1
  }

  debtar="$VER_DIR/${PKG}_${ver}.debian.tar.xz"
  [ -f "$debtar" ] || { echo "Missing $debtar" >&2; exit 1; }
  types=$(tar -tvf "$debtar")
  paths=$(tar -tf "$debtar")
  if grep -qvE '^[-d]' <<< "$types"; then
    echo "Disallowed file type in $debtar" >&2
    exit 1
  fi
  if grep -qvE '^debian(/|$)' <<< "$paths" || grep -qE '(^|/)\.\.(/|$)' <<< "$paths"; then
    echo "Unexpected path in $debtar" >&2
    exit 1
  fi

  rm -rf "$WORKDIR/deb"
  mkdir "$WORKDIR/deb"
  tar --no-same-owner --no-same-permissions -xf "$debtar" -C "$WORKDIR/deb"
  [[ "$(cat "$WORKDIR/deb/debian/commit")" =~ ^[0-9a-f]{7}$ ]] || { echo "Invalid debian/commit in $debtar" >&2; exit 1; }
  [ "$(head -1 "$WORKDIR/deb/debian/changelog")" = "$PKG ($ver) $dist; urgency=medium" ] || {
    echo "Unexpected debian/changelog header in $debtar" >&2
    exit 1
  }
  diff -ru --exclude=changelog --exclude=commit "$WORKDIR/expected-debian" "$WORKDIR/deb/debian"
done

# Import GPG key and sign
export GNUPGHOME="$WORKDIR/gnupg"
mkdir "$GNUPGHOME"
printf '%s' "$GPG_PASSPHRASE" > "$GNUPGHOME/passphrase"
printf 'batch\npinentry-mode loopback\npassphrase-file %s\n' "$GNUPGHOME/passphrase" > "$GNUPGHOME/gpg.conf"
printf '%s\n' "$GPG_KEY" | gpg --batch --quiet --import
gpg --list-secret-keys --with-colons | awk -F: '$1 == "fpr" { print $10 }' | grep -qxF "$GPG_FINGERPRINT" || {
  echo "Expected GPG fingerprint $GPG_FINGERPRINT not found in imported secret keys" >&2
  exit 1
}

debsign -k"${GPG_FINGERPRINT}!" -- "${CHANGES[@]}"

# Configure SFTP upload with pinned Launchpad host key (SHA256:MGq+4hxD7RduVTcfwlwwboZnsgJC6SL/NltM8ye+gNg)
eval "$(ssh-agent -s)" >/dev/null
printf '%s\n' "$LAUNCHPAD_SSH_KEY" | ssh-add -

LAUNCHPAD_HOST_KEY="ppa.launchpad.net ssh-rsa AAAAB3NzaC1yc2EAAAABIwAAAQEA0aKz5UTUndYgIGG7dQBV+HaeuEZJ2xPHo2DS2iSKvUL4xNMSAY4UguNW+pX56nAQmZKIZZ8MaEvSj6zMEDiq6HFfn5JcTlM80UwlnyKe8B8p7Nk06PPQLrnmQt5fh0HmEcZx+JU9TZsfCHPnX7MNz4ELfZE6cFsclClrKim3BHUIGq//t93DllB+h4O9LHjEUsQ1Sr63irDLSutkLJD6RXchjROXkNirlcNVHH/jwLWR5RcYilNX7S5bIkK8NlWPjsn/8Ua5O7I9/YoE97PpO6i73DTGLh5H9JN/SITwCKBkgSDWUt61uPK3Y11Gty7o2lWsBjhBUm2Y38CBsoGmBw=="
mkdir -p -m 700 ~/.ssh
touch ~/.ssh/known_hosts
grep -qxF "$LAUNCHPAD_HOST_KEY" ~/.ssh/known_hosts || printf '%s\n' "$LAUNCHPAD_HOST_KEY" >> ~/.ssh/known_hosts

cat > "$WORKDIR/dput.cf" <<EOF
[DEFAULT]
hash = md5
allow_unsigned_uploads = 0
allow_dcut = 0
run_lintian = 0
run_dinstall = 0
check_version = 0
scp_compress = 0
post_upload_command =
pre_upload_command =
allowed_distributions = (?!UNRELEASED)
progress_indicator = 0

[ssh-ppa]
fqdn = ppa.launchpad.net
method = sftp
incoming = ~%(ssh-ppa)s
login = $LAUNCHPAD_SSH_USER
EOF

dput -c "$WORKDIR/dput.cf" -- "ssh-ppa:$PPA" "${CHANGES[@]}"
