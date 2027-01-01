#!/bin/bash
# Creates one unsigned source package per Ubuntu release in build/<version>/
# Usage: [PPA=owner/name] ./build-source.sh release|git|<lact version> [package revision]
#   release  latest release
#   git      latest commit of the default branch
#   PPA      do nothing if this PPA already has the version
# Needs: cargo curl git debhelper devscripts
set -euo pipefail

REVISION=${2:-1}
REPO=https://github.com/ilya-zlobintsev/LACT

ROOT=$(dirname "$(realpath "$0")")
_SERIES=${SERIES:-}
_RUST_VERSION=${RUST_VERSION:-}
source "$ROOT/config.env"
read -ra SERIES <<< "${_SERIES:-$SERIES}"
RUST_VERSION=${_RUST_VERSION:-$RUST_VERSION}
MAINTAINER=$(sed -n 's/^Maintainer: //p' "$ROOT/debian/control")
export GIT_DIR=$ROOT/build/LACT.git
[ -d "$GIT_DIR" ] || git clone -q --mirror --filter=tree:0 "$REPO" "$GIT_DIR"
git fetch -q --prune

LATEST=$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -xE 'v[0-9.]+' | head -1)
case $1 in
  git)
    REF=$(git rev-parse HEAD)
    # higher than the latest release, lower than the next one
    VERSION=${LATEST#v}+git$(TZ=UTC git show -s --format=%cd --date=format-local:%Y%m%d%H%M).${REF::7}
    CHANGES=$REPO/commit/$REF
    ;;
  *)
    [ "$1" = release ] && REF=$LATEST || REF=v$1
    VERSION=${REF#v}
    CHANGES=$REPO/releases/tag/$REF
    ;;
esac
COMMIT=$(git rev-parse --short=7 "$REF^{commit}")
unset GIT_DIR

if [ -n "${PPA:-}" ]; then
  PUBLISHED=$(curl -fsSG "https://api.launchpad.net/1.0/~${PPA%/*}/+archive/ubuntu/${PPA#*/}" \
    -d ws.op=getPublishedSources -d source_name=lact -d exact_match=true \
    --data-urlencode "version=$VERSION-$REVISION~ubuntu${SERIES[-1]%:*}.1")
  if ! grep -q '"total_size": 0' <<< "$PUBLISHED"; then
    echo "$VERSION-$REVISION is already in ppa:$PPA"
    exit
  fi
fi

OUT=$ROOT/build/$VERSION
SRC=$OUT/LACT
ORIG=$OUT/lact_$VERSION.orig.tar.gz
VENDOR=$OUT/lact_$VERSION.orig-vendor.tar.xz
rm -rf "$SRC"
mkdir -p "$SRC"

# Launchpad rejects different orig files for the same version, so a new revision has to reuse the published ones
if [ -n "${PPA:-}" ] && [ "$REVISION" != 1 ]; then
  for file in "$ORIG" "$VENDOR"; do
    curl -fL "https://ppa.launchpadcontent.net/$PPA/ubuntu/pool/main/l/lact/${file##*/}" -o "$file"
  done
fi

[ -f "$ORIG" ] || { curl -fL "$REPO/archive/$REF.tar.gz" -o "$ORIG.tmp" && mv "$ORIG.tmp" "$ORIG"; }
tar -xf "$ORIG" -C "$SRC" --strip-components=1

if [ ! -f "$VENDOR" ]; then
  (cd "$SRC" && cargo vendor --locked > "$OUT/config.toml")
  mv "$OUT/config.toml" "$SRC/vendor/"
  tar -C "$SRC" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -c vendor | xz -T0 > "$VENDOR.tmp"
  mv "$VENDOR.tmp" "$VENDOR"
else
  tar -xf "$VENDOR" -C "$SRC"
fi

cp -r "$ROOT/debian" "$SRC/"
sed -i "s/@RUST_VERSION@/$RUST_VERSION/g" "$SRC/debian/control" "$SRC/debian/rules"
echo "$COMMIT" > "$SRC/debian/commit"

cd "$SRC"
for series in "${SERIES[@]}"; do
  cat > debian/changelog <<EOF
lact ($VERSION-$REVISION~ubuntu${series%:*}.1) ${series#*:}; urgency=medium

  * $CHANGES

 -- $MAINTAINER  $(date -R)
EOF
  # -d: the build dependencies are only needed on Launchpad
  debuild --no-lintian -S -sa -d -us -uc
done
