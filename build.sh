#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-build}"
rm -rf "$out/NearClip.app" "$out/NearClip.app.dSYM"
mkdir -p "$out/NearClip.app/Contents/MacOS" "$out/NearClip.app/Contents/Resources" "$out/module-cache"
sdk="$(xcrun --show-sdk-path)"
sources=()
swift_flags=(-swift-version 5 -O -g -warnings-as-errors -parse-as-library)
if [[ "${NEARCLIP_DIAGNOSTICS:-0}" == 1 ]]; then
  swift_flags+=(-D NEARCLIP_DIAGNOSTICS)
fi
for file in Sources/*.swift; do
  if [[ "$file" == "Sources/BundledSmoke.swift" && "${NEARCLIP_DIAGNOSTICS:-0}" != 1 ]]; then
    continue
  fi
  sources+=("$file")
done
for arch in arm64 x86_64; do
  objdir="$out/obj-$arch"
  rm -rf "$objdir"
  mkdir -p "$objdir"
  python3 - "$objdir" "${sources[@]}" > "$objdir/map.json" <<'PY'
import json, pathlib, sys
objdir = pathlib.Path(sys.argv[1])
mapping = {"": {"swiftmodule": str(objdir / "NearClip.swiftmodule")}}
for src in sys.argv[2:]:
    mapping[src] = {"object": str(objdir / (pathlib.Path(src).stem + ".o"))}
print(json.dumps(mapping))
PY
  xcrun swiftc "${swift_flags[@]}" -target "$arch-apple-macos13.0" -sdk "$sdk" \
    -module-name NearClip -output-file-map "$objdir/map.json" \
    -module-cache-path "$out/module-cache" "${sources[@]}" \
    -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker Info.plist -o "$out/NearClip-$arch"
done
xcrun lipo -create "$out/NearClip-arm64" "$out/NearClip-x86_64" -output "$out/NearClip.app/Contents/MacOS/NearClip"
xcrun dsymutil "$out/NearClip.app/Contents/MacOS/NearClip" -o "$out/NearClip.app.dSYM"
rm -rf "$out/NearClip-arm64" "$out/NearClip-x86_64" "$out/obj-arm64" "$out/obj-x86_64"
ditto Resources "$out/NearClip.app/Contents/Resources"
cp Info.plist "$out/NearClip.app/Contents/Info.plist"
cp LICENSE "$out/NearClip.app/Contents/Resources/NearClip-LICENSE.txt"
cp THIRD_PARTY_NOTICES.md "$out/NearClip.app/Contents/Resources/THIRD_PARTY_NOTICES.md"
xcrun swift -module-cache-path "$out/module-cache" scripts/make-icon.swift "$out/AppIcon.iconset"
xcrun iconutil -c icns "$out/AppIcon.iconset" -o "$out/NearClip.app/Contents/Resources/AppIcon.icns"
bash scripts/build-keychain-helper.sh "$out/NearClip.app"
bash scripts/build-updater.sh "$out/NearClip.app"
bash scripts/sign-app.sh "$out/NearClip.app"
echo "Built $out/NearClip.app"
