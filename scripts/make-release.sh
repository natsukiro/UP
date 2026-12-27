#!/bin/zsh
# Builds UP! for Apple Silicon and Intel (or native with --native) and packs it into a DMG, ZIP, and checksums.txt.
set -euo pipefail
cd "$(dirname "$0")/.."

BUILD_FLAG="--universal"
ARG_VERSION=""
for arg in "$@"; do
  if [[ "$arg" == "--native" ]]; then
    BUILD_FLAG=""
  elif [[ "$arg" == "--universal" ]]; then
    BUILD_FLAG="--universal"
  elif [[ -z "$ARG_VERSION" ]]; then
    ARG_VERSION="$arg"
  fi
done

if [[ -n "$ARG_VERSION" ]]; then
  VERSION_OVERRIDE="$ARG_VERSION" ./scripts/build-app.sh ${BUILD_FLAG}
else
  ./scripts/build-app.sh ${BUILD_FLAG}
fi

APP="dist/UP!.app"
PLIST="$APP/Contents/Info.plist"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")

DMG="dist/UP-$VERSION.dmg"
ZIP="dist/UP-$VERSION.zip"
CHECKSUMS="dist/checksums.txt"
STAGE=$(mktemp -d)
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG" "$ZIP" "$CHECKSUMS"
hdiutil create -volname "UP! $VERSION" -srcfolder "$STAGE" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
ditto -c -k --keepParent "$APP" "$ZIP"

lipo -archs "$APP/Contents/MacOS/UP"
shasum -a 256 "$DMG" "$ZIP" | tee "$CHECKSUMS"
echo "Done: $DMG, $ZIP, and $CHECKSUMS"
