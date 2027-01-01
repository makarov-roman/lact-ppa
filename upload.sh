#!/bin/bash
# Signs the source packages in build/ and uploads them, used by the GitHub workflow
# Usage: PPA=owner/name GPG_KEY=... GPG_PASSPHRASE=... ./upload.sh
set -euo pipefail

GNUPGHOME=$(mktemp -d)
export GNUPGHOME
trap 'gpgconf --kill gpg-agent; rm -rf "$GNUPGHOME"' EXIT
printf '%s' "$GPG_PASSPHRASE" > "$GNUPGHOME/passphrase"
printf 'batch\npinentry-mode loopback\npassphrase-file %s\n' "$GNUPGHOME/passphrase" > "$GNUPGHOME/gpg.conf"
gpg --import <<< "$GPG_KEY"
FINGERPRINT=$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr/ { print $10; exit }')

cd "$(dirname "$0")"
debsign -k"$FINGERPRINT" build/*/*_source.changes
dput ${DPUT_ARGS:-} "ppa:$PPA" build/*/*_source.changes
