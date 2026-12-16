#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-build}"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)
NEARCLIP_REQUIRE_STABLE_SIGNING=1 bash build.sh "$out"
rm -rf "$out/dmg-stage"
mkdir -p "$out/dmg-stage"
ditto "$out/NearClip.app" "$out/dmg-stage/NearClip.app"
ln -sfn /Applications "$out/dmg-stage/Applications"
dmg="$out/NearClip-$version-build$build-macOS.dmg"
zip="$out/NearClip-$version-build$build-macOS.zip"
hdiutil create -volname NearClip -srcfolder "$out/dmg-stage" -ov -format UDZO "$dmg"
ditto -c -k --sequesterRsrc --keepParent "$out/NearClip.app" "$zip"
if [[ -n "${NOTARY_PROFILE:-}" ]]; then
  : "${SIGNING_IDENTITY:?SIGNING_IDENTITY is required for notarization}"
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$out/NearClip.app/Contents/Helpers/NearClipUpdater.app"
  xcrun stapler staple "$out/NearClip.app"
  xcrun stapler staple "$dmg"
  ditto -c -k --sequesterRsrc --keepParent "$out/NearClip.app" "$zip"
fi
(cd "$out" && shasum -a 256 "$(basename "$dmg")" "$(basename "$zip")" > SHA256SUMS.txt)
rm -rf "$out/dmg-stage"
echo "Packaged NearClip $version build $build in $out"
