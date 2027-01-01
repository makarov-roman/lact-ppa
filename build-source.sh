#!/bin/bash
# Creates one unsigned source package per Ubuntu release in build/<version>/
# Usage: [PPA=owner/name] ./build-source.sh release|git|<lact version> [package revision]
#   release  latest release (packages as lact)
#   git      latest commit of the default branch (packages as lact-git)
#   PPA      skip series already in this PPA and reuse published orig tarballs
# Needs: cargo curl git jq debhelper devscripts xz-utils
set -euo pipefail

TARGET=${1:?Usage: [PPA=owner/name] ./build-source.sh release|git|<lact version> [package revision]}
REVISION=${2:-1}
REPO=https://github.com/ilya-zlobintsev/LACT
CURL=(curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 15 --max-time 300)

[[ "$TARGET" =~ ^(release|git|v?[0-9]+(\.[0-9]+)+)$ ]] || { echo "Invalid target: $TARGET" >&2; exit 1; }
[[ "$REVISION" =~ ^[1-9][0-9]*$ ]] || { echo "Invalid revision: $REVISION" >&2; exit 1; }
if [ -n "${PPA:-}" ]; then
  [[ "$PPA" =~ ^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$ ]] || { echo "Invalid PPA: $PPA" >&2; exit 1; }
fi

if [ "$TARGET" = git ]; then
  PKG=lact-git
  OTHER_PKG=lact
else
  PKG=lact
  OTHER_PKG=lact-git
fi

ROOT=$(dirname "$(realpath "$0")")
_SERIES=${SERIES:-}
_RUST_VERSION=${RUST_VERSION:-}
# shellcheck source=config.env
source "$ROOT/config.env"
read -ra SERIES <<< "${_SERIES:-$SERIES}"
RUST_VERSION=${_RUST_VERSION:-$RUST_VERSION}
[[ "$RUST_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]] || { echo "Invalid RUST_VERSION: $RUST_VERSION" >&2; exit 1; }
for series in "${SERIES[@]}"; do
  [[ "$series" =~ ^[0-9.]+:[a-z]+$ ]] || { echo "Invalid SERIES entry: $series" >&2; exit 1; }
done

MAINTAINER=$(sed -n 's/^Maintainer: //p' "$ROOT/debian/control")
export GIT_DIR=$ROOT/build/LACT.git
[ -d "$GIT_DIR" ] || git clone -q --mirror --filter=tree:0 "$REPO" "$GIT_DIR"
git fetch -q --prune

LATEST=$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -xE 'v[0-9]+(\.[0-9]+)+' | head -1)
case $TARGET in
  git)
    FULL_SHA=$(git rev-parse HEAD)
    COMMIT=${FULL_SHA::7}
    # higher than the latest release, lower than the next one
    VERSION=${LATEST#v}+git$(TZ=UTC git show -s --format=%cd --date=format-local:%Y%m%d%H%M "$FULL_SHA").$COMMIT
    CHANGES=$REPO/commit/$FULL_SHA
    ;;
  *)
    [ "$TARGET" = release ] && REF=$LATEST || REF=v${TARGET#v}
    FULL_SHA=$(git rev-parse "$REF^{commit}")
    COMMIT=${FULL_SHA::7}
    VERSION=${REF#v}
    CHANGES=$REPO/releases/tag/$REF
    ;;
esac
unset GIT_DIR

REUSE=
if [ -n "${PPA:-}" ]; then
  PUBLISHED=$("${CURL[@]}" -G "https://api.launchpad.net/1.0/~${PPA%/*}/+archive/ubuntu/${PPA#*/}" \
    -d ws.op=getPublishedSources -d source_name="$PKG" -d exact_match=true |
    jq -r '.entries[].source_package_version')
  MISSING=()
  for series in "${SERIES[@]}"; do
    awk -v p="$VERSION-" -v s="~ubuntu${series%:*}.1" -v r="$REVISION" '
      index($0, p) == 1 { v = substr($0, length(p) + 1); n = index(v, s)
        if (n && substr(v, n) == s && substr(v, 1, n - 1) + 0 >= r) f = 1 }
      END { exit !f }' <<< "$PUBLISHED" || MISSING+=("$series")
  done
  if [ ${#MISSING[@]} = 0 ]; then
    echo "$PKG $VERSION-$REVISION is already in ppa:$PPA"
    exit
  fi
  SERIES=("${MISSING[@]}")
  REUSE=$(awk -v p="$VERSION-" 'index($0, p) == 1 { print; exit }' <<< "$PUBLISHED")
fi

OUT=$ROOT/build/$VERSION
SRC=$OUT/LACT
ORIG=$OUT/${PKG}_$VERSION.orig.tar.gz
VENDOR=$OUT/${PKG}_$VERSION.orig-vendor.tar.xz
rm -rf "$SRC" "$OUT"/*_source.build
mkdir -p "$SRC"

# Launchpad rejects different orig files for the same upstream version, so reuse the published ones
if [ -n "$REUSE" ]; then
  POOL="https://ppa.launchpadcontent.net/$PPA/ubuntu/pool/main/${PKG::1}/$PKG"
  DSC=$OUT/${PKG}_$REUSE.dsc
  "${CURL[@]}" "$POOL/${PKG}_$REUSE.dsc" -o "$DSC"
  for file in "$ORIG" "$VENDOR"; do
    "${CURL[@]}" "$POOL/${file##*/}" -o "$file"
    expected=$(awk -v f="${file##*/}" '/^Checksums-Sha256:/{s=1;next} /^[^ ]/{s=0} s && $3==f {print $1; exit}' "$DSC")
    [ -n "$expected" ] || { echo "Missing SHA-256 for ${file##*/} in $DSC" >&2; exit 1; }
    printf '%s  %s\n' "$expected" "$file" | sha256sum -c -
  done
  rm -f "$DSC"
fi

[ -f "$ORIG" ] || { "${CURL[@]}" "$REPO/archive/$FULL_SHA.tar.gz" -o "$ORIG.tmp" && mv "$ORIG.tmp" "$ORIG"; }
tar --no-same-owner --no-same-permissions -xf "$ORIG" -C "$SRC" --strip-components=1

for forbidden in "$SRC/.cargo" "$SRC/debian"; do
  if [ -e "$forbidden" ] || [ -L "$forbidden" ]; then
    echo "Refusing upstream path: $forbidden" >&2
    exit 1
  fi
done

if [ ! -f "$VENDOR" ]; then
  # Override upstream rust-toolchain.toml so rustup cannot execute an upstream-supplied binary
  if command -v rustup >/dev/null; then
    TOOLCHAIN=${RUSTUP_TOOLCHAIN:-$(rustup default | awk '{print $1}')}
    [ -n "$TOOLCHAIN" ] || { echo "Could not determine fixed rustup toolchain" >&2; exit 1; }
    (cd "$SRC" && RUSTUP_TOOLCHAIN="$TOOLCHAIN" cargo vendor --locked > "$OUT/config.toml")
  else
    (cd "$SRC" && cargo vendor --locked > "$OUT/config.toml")
  fi
  mv "$OUT/config.toml" "$SRC/vendor/"
  tar -C "$SRC" --sort=name --mtime=@0 --owner=0 --group=0 --numeric-owner -c vendor | xz -T0 > "$VENDOR.tmp"
  mv "$VENDOR.tmp" "$VENDOR"
else
  vendor_paths=$(tar -tf "$VENDOR")
  if grep -qvE '^vendor(/|$)' <<< "$vendor_paths" || grep -qE '(^|/)\.\.(/|$)' <<< "$vendor_paths"; then
    echo "Unexpected path in $VENDOR" >&2
    exit 1
  fi
  tar --no-same-owner --no-same-permissions -xf "$VENDOR" -C "$SRC"
fi

rm -rf "$SRC/debian"
cp -r --no-dereference "$ROOT/debian" "$SRC/"
sed -i -e "s/@RUST_VERSION@/$RUST_VERSION/g" -e "s/@PKG@/$PKG/g" -e "s/@OTHER_PKG@/$OTHER_PKG/g" \
  "$SRC/debian/control" "$SRC/debian/rules"
if [ "$PKG" = lact-git ]; then
  sed -i 's/^@GIT_ONLY@//' "$SRC/debian/control"
else
  sed -i '/^@GIT_ONLY@/d' "$SRC/debian/control"
fi
echo "$COMMIT" > "$SRC/debian/commit"

cd "$SRC"
for series in "${SERIES[@]}"; do
  cat > debian/changelog <<EOF
$PKG ($VERSION-$REVISION~ubuntu${series%:*}.1) ${series#*:}; urgency=medium

  * $CHANGES

 -- $MAINTAINER  $(date -R)
EOF
  # -d: the build dependencies are only needed on Launchpad
  debuild --no-lintian -S -sa -d -us -uc
done

rm -rf "$SRC" "$OUT"/*_source.build
