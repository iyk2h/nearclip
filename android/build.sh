#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/build/android"
export JAVA_HOME="${JAVA_HOME:-$out/java/Contents/Home}"
export PATH="$JAVA_HOME/bin:$PATH"
tools="${ANDROID_BUILD_TOOLS:-$out/android-15}"
sdk="${ANDROID_JAR:-$out/android-35/android.jar}"
mkdir -p "$out"
if [[ ! -f "$out/zxing.jar" ]]; then
  curl -fsSL https://repo.maven.apache.org/maven2/com/google/zxing/core/3.5.3/core-3.5.3.jar -o "$out/zxing.jar"
fi
if command -v shasum >/dev/null 2>&1; then
  echo "8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82  $out/zxing.jar" | shasum -a 256 -c -
else
  echo "8d8064c1636fdaef7189dd9055c7d59950a8940a12f2293956446ec3c109fd82  $out/zxing.jar" | sha256sum -c -
fi
temp=$(mktemp -d "$out/compile.XXXXXX")
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/classes" "$temp/gen"
"$tools/aapt2" compile --dir android/res -o "$temp/res.zip"
"$tools/aapt2" link -A android/assets -I "$sdk" --manifest android/AndroidManifest.xml --java "$temp/gen" -o "$temp/base.apk" "$temp/res.zip"
javac --release 17 -classpath "$sdk:$out/zxing.jar" -d "$temp/classes" "$temp/gen/dev/nearclip/phone/R.java" android/src/dev/nearclip/phone/*.java
jar cf "$temp/classes.jar" -C "$temp/classes" .
"$tools/d8" --min-api 33 --lib "$sdk" --output "$temp" "$temp/classes.jar" "$out/zxing.jar"
(cd "$temp" && zip -q base.apk classes.dex)
"$tools/zipalign" -f 4 "$temp/base.apk" "$temp/aligned.apk"
if [[ ! -f "$out/debug.jks" ]]; then
  keytool -genkeypair -alias debug -keyalg RSA -keysize 2048 -keystore "$out/debug.jks" -storepass android -validity 3650 -dname "CN=NearClip Local Debug"
fi
"$tools/apksigner" sign --ks "$out/debug.jks" --ks-pass pass:android --out "$out/NearClip-debug.apk" "$temp/aligned.apk"
"$tools/apksigner" verify --verbose "$out/NearClip-debug.apk"
