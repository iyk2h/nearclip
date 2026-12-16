#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-build}"
mkdir -p "$out/module-cache"
sources=(Sources/CrashReport.swift Sources/FinderFileDrop.swift Sources/Language.swift Sources/DockSwipe.swift Sources/ConnectionHealth.swift Sources/UpdateChecker.swift Sources/MouseGeometry.swift Sources/SharingProtocol.swift Sources/FileTransfer.swift Sources/MouseSharing.swift Sources/Preferences.swift Sources/Core.swift Sources/Clipboard.swift Sources/MotionDatagram.swift Sources/Transport.swift Sources/Pairing.swift protocol/SingleFileInvite.swift)
if [[ "${2:-}" == --windows-interop ]]; then
  xcrun swiftc -swift-version 5 -parse-as-library -module-cache-path "$out/module-cache" \
    "${sources[@]}" protocol/WindowsInterop/Responder.swift -o "$out/WindowsResponder"
  exec dotnet run --project protocol/WindowsInterop -- "$out/WindowsResponder"
fi
if [[ "${2:-}" == --pointer-benchmark ]]; then
  xcrun swiftc -swift-version 5 -O -parse-as-library -module-cache-path "$out/module-cache" \
    "${sources[@]}" scripts/benchmark-pointer.swift -o "$out/PointerBenchmark"
  exec "$out/PointerBenchmark"
fi
xcrun swiftc -swift-version 5 -Onone -parse-as-library -module-cache-path "$out/module-cache" \
  "${sources[@]}" Tests/*.swift -o "$out/NearClipTests"
"$out/NearClipTests" "${@:2}"
