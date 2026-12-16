#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/lib-signing.sh
app="${1:?Usage: build-updater.sh APP}"
vendor="$(bash scripts/fetch-sparkle.sh)"
helper="$app/Contents/Helpers/NearClipUpdater.app"
mkdir -p "$helper/Contents/MacOS" "$helper/Contents/Frameworks" "$helper/Contents/Resources"
ditto Helpers/ko.lproj "$helper/Contents/Resources/ko.lproj"
mkdir -p "$helper/Contents/Resources/en.lproj"
touch "$helper/Contents/Resources/en.lproj/Localizable.strings"
ditto "$vendor/Sparkle.framework" "$helper/Contents/Frameworks/Sparkle.framework"
cp "$vendor/LICENSE" "$helper/Contents/Resources/Sparkle-LICENSE.txt"
if [[ -f "$app/Contents/Resources/AppIcon.icns" ]]; then
  cp "$app/Contents/Resources/AppIcon.icns" "$helper/Contents/Resources/AppIcon.icns"
fi
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
cat > "$helper/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.nearclip.updater</string>
<key>CFBundleName</key><string>NearClip Update</string>
<key>CFBundleExecutable</key><string>NearClipUpdater</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
for arch in arm64 x86_64; do
  xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O2 -fobjc-arc -Wall -Wextra -Werror \
    -framework AppKit -framework Security -F "$vendor" -framework Sparkle \
    -Wl,-rpath,@executable_path/../Frameworks Helpers/NearClipUpdater.m -o "$helper/Contents/MacOS/updater-$arch"
done
xcrun lipo -create "$helper/Contents/MacOS/updater-arm64" "$helper/Contents/MacOS/updater-x86_64" -output "$helper/Contents/MacOS/NearClipUpdater"
rm "$helper/Contents/MacOS/updater-arm64" "$helper/Contents/MacOS/updater-x86_64"
identity="$(resolve_signing_identity)"
# Keep hardened runtime enabled on certificate-signed builds. Local self-signed
# certificates have no Apple Team ID, so they only add disable-library-validation.
options=(--timestamp=none)
helper_entitlements=()
if is_notarized_identity "$identity"; then
  options=(--options runtime --timestamp)
elif [[ "$identity" != "-" ]]; then
  options=(--options runtime --timestamp=none)
  helper_entitlements=(--entitlements Helpers/NearClipUpdater-selfsigned.entitlements)
fi
framework="$helper/Contents/Frameworks/Sparkle.framework/Versions/B"
for service in "$framework"/XPCServices/*.xpc; do
  codesign --force "${options[@]}" --preserve-metadata=entitlements --sign "$identity" "$service"
done
codesign --force "${options[@]}" --sign "$identity" "$framework/Autoupdate"
codesign --force "${options[@]}" --sign "$identity" "$framework/Updater.app"
codesign --force "${options[@]}" --sign "$identity" "$helper/Contents/Frameworks/Sparkle.framework"
codesign --force "${options[@]}" ${helper_entitlements[@]+"${helper_entitlements[@]}"} --sign "$identity" "$helper"
codesign --verify --deep --strict "$helper"
