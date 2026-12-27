#!/bin/zsh
# Builds a release "UP!.app" into ./dist
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION_OVERRIDE:-$([[ -f VERSION ]] && tr -d '[:space:]' < VERSION || echo '1.5.0')}"
UP_GITHUB_REPO="${UP_GITHUB_REPO:-natsukiro/UP}"
UP_PATCH_VERSION="$(sed -n 's/.*static let displayPatch = "\([^"]*\)".*/\1/p' Sources/UP/Core/PatchInfo.swift | head -n 1)"
UP_PATCH_VERSION="${UP_PATCH_VERSION:-26.24}"

if [[ "${1:-}" == "--universal" ]]; then
  swift build -c release --arch arm64 --arch x86_64
  BINARY=.build/apple/Products/Release/UP
else
  swift build -c release
  BINARY=.build/release/UP
fi
APP="dist/UP!.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/UP"
[[ -f Resources/AppIcon.icns ]] && cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>UP!</string>
    <key>CFBundleDisplayName</key><string>UP!</string>
    <key>CFBundleIdentifier</key><string>cz.techtools.up</string>
    <key>CFBundleExecutable</key><string>UP</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>UPGitHubRepo</key><string>${UP_GITHUB_REPO}</string>
    <key>UPPatchVersion</key><string>${UP_PATCH_VERSION}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP"
echo "Done: $APP (v${VERSION}, patch ${UP_PATCH_VERSION}, repo ${UP_GITHUB_REPO})"
