#!/bin/bash
# Download the xe-guest-utilities .deb into localdebs/ so the image pipeline
# can install it into the image (inlined as base64 in the NoCloud seed).
#
# Idempotent: skips the download if a xe-guest-utilities .deb is already in
# localdebs/ (use --force to download again).
#
# Environment overrides:
#   XE_GUEST_UTILITIES_VERSION  release version to fetch (default: 8.4.0)
#   XE_GUEST_UTILITIES_SHA256   expected sha256; verified automatically for
#                               the default version, otherwise only if set.
set -euE -o pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOCALDEBS="$REPO_ROOT/localdebs"

VERSION="${XE_GUEST_UTILITIES_VERSION:-8.4.0}"
DEB="xe-guest-utilities_${VERSION}-1_amd64.deb"
URL="https://github.com/xenserver/xe-guest-utilities/releases/download/v${VERSION}/${DEB}"

# sha256 of the pinned default release
DEFAULT_SHA256="d5515e73f2ffc7223ceb1f3fe1212ff2d6e31dda49f861c50a07d00c3a7f4ef3"

FORCE=0
[ "${1:-}" = "--force" ] && FORCE=1

mkdir -p "$LOCALDEBS"

existing="$(find "$LOCALDEBS" -maxdepth 1 -name 'xe-guest-utilities*_amd64.deb' -print -quit)"
if [ -n "$existing" ] && [ "$FORCE" -eq 0 ]; then
    echo "xe-guest-utilities already present: $existing"
    echo "(use --force or XE_GUEST_UTILITIES_VERSION to fetch another one)"
    exit 0
fi

echo "Downloading: $URL"
curl -fL --retry 3 -o "$LOCALDEBS/$DEB.part" "$URL"
mv "$LOCALDEBS/$DEB.part" "$LOCALDEBS/$DEB"

if [ "$VERSION" = "8.4.0" ]; then
    echo "${DEFAULT_SHA256}  $LOCALDEBS/$DEB" | sha256sum -c -
elif [ -n "${XE_GUEST_UTILITIES_SHA256:-}" ]; then
    echo "${XE_GUEST_UTILITIES_SHA256}  $LOCALDEBS/$DEB" | sha256sum -c -
else
    echo "warning: no checksum verification for version $VERSION" >&2
fi

echo "OK: $LOCALDEBS/$DEB"
