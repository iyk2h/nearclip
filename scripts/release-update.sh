#!/bin/bash
# Publish a reviewed, committed release. Assets must exist before the feed moves.
set -euo pipefail
cd "$(dirname "$0")/.."
package="${1:?Usage: release-update.sh PACKAGE_DIR RELEASE_NOTES}"
notes="${2:?Usage: release-update.sh PACKAGE_DIR RELEASE_NOTES}"
[[ -z "$(git status --porcelain)" ]] || { echo 'Commit reviewed source changes before publishing.' >&2; exit 1; }
[[ "$(git rev-parse --abbrev-ref HEAD)" == "main" ]] || { echo 'Publish releases only from main.' >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$package/NearClip.app/Contents/Info.plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$package/NearClip.app/Contents/Info.plist")
tag="v$version-build$build"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-build[0-9]+$ ]] || exit 1
! git rev-parse -q --verify "refs/tags/$tag" >/dev/null || { echo "Tag $tag already exists." >&2; exit 1; }
zip="$package/NearClip-$version-build$build-macOS.zip"
dmg="$package/NearClip-$version-build$build-macOS.dmg"
[[ -f "$zip" && -f "$dmg" && -f "$notes" ]] || exit 1
# Do not publish stale packages or mismatched checksum files under a new tag.
[[ "$version" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)" &&
   "$build" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Info.plist)" ]] || {
  echo 'Package version differs from committed source.' >&2; exit 1;
}
(cd "$package" && shasum -a 256 -c SHA256SUMS.txt)
lipo "$package/NearClip.app/Contents/MacOS/NearClip" -verify_arch arm64
lipo "$package/NearClip.app/Contents/MacOS/NearClip" -verify_arch x86_64
lipo "$package/NearClip.app/Contents/Helpers/NearClipKeyStore" -verify_arch arm64
lipo "$package/NearClip.app/Contents/Helpers/NearClipKeyStore" -verify_arch x86_64
lipo "$package/NearClip.app/Contents/Helpers/NearClipUpdater.app/Contents/MacOS/NearClipUpdater" -verify_arch arm64
lipo "$package/NearClip.app/Contents/Helpers/NearClipUpdater.app/Contents/MacOS/NearClipUpdater" -verify_arch x86_64
if otool -L "$package/NearClip.app/Contents/MacOS/NearClip" | grep -q WebKit; then
  echo 'Release binary must not link WebKit.' >&2; exit 1
fi
bash scripts/verify-updater.sh "$package/NearClip.app"
diag_out="$(mktemp -d "${TMPDIR:-/tmp}/nearclip-release-diag.XXXXXX")"
draft_created=0
cleanup() {
  rm -rf "$diag_out"
  if [[ "$draft_created" == 1 ]]; then
    gh release delete "$tag" --repo iyk2h/nearclip-releases --yes >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
NEARCLIP_DIAGNOSTICS=1 NEARCLIP_REQUIRE_STABLE_SIGNING=1 bash build.sh "$diag_out"
xcrun swiftc -parse-as-library scripts/with-drop-fixture.swift -o "$diag_out/check-drops"
"$diag_out/check-drops" "$diag_out/NearClip.app"
python3 scripts/prepare-update.py "$package/NearClip.app" "$zip" "$package/appcast.xml" --notes-file "$notes"
git push origin HEAD:main
gh release create "$tag" "$zip" "$dmg" "$package/SHA256SUMS.txt" --repo iyk2h/nearclip-releases \
  --target "$(git rev-parse HEAD)" --draft --prerelease --title "NearClip $version · build $build beta" --notes-file "$notes"
draft_created=1
gh release edit "$tag" --repo iyk2h/nearclip-releases --draft=false
draft_created=0
mkdir -p updates
cp "$package/appcast.xml" updates/appcast.xml
git add updates/appcast.xml
git commit -m "Publish signed update feed for $tag"
git push origin HEAD:main
appcast_sha=$(gh api repos/iyk2h/nearclip-releases/contents/updates/appcast.xml --jq '.sha' 2>/dev/null || true)
appcast_b64=$(base64 < updates/appcast.xml | tr -d '\n')
if [[ -n "$appcast_sha" ]]; then
  gh api --method PUT repos/iyk2h/nearclip-releases/contents/updates/appcast.xml \
    -f message="Publish signed update feed for $tag" -f content="$appcast_b64" -f sha="$appcast_sha" >/dev/null
else
  gh api --method PUT repos/iyk2h/nearclip-releases/contents/updates/appcast.xml \
    -f message="Publish signed update feed for $tag" -f content="$appcast_b64" >/dev/null
fi
printf 'Published %s and signed update feed.\n' "$tag"
