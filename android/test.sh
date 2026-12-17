#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/build/android/tests"
export JAVA_HOME="${JAVA_HOME:-$PWD/build/android/java/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
mkdir -p "$out"
xcrun swiftc -parse-as-library -module-cache-path "$out/cache" Sources/PhoneLink.swift android/tests/PhoneFixture.swift -o "$out/fixture"
javac --release 17 -d "$out" android/src/dev/nearclip/phone/Channel.java android/tests/ChannelTest.java
"$out/fixture" | java -cp "$out" dev.nearclip.phone.ChannelTest
