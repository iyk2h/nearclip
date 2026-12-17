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
cp -R android/assets "$temp/assets"
cp LICENSE "$temp/assets/NearClip-LICENSE.txt"
"$tools/aapt2" link -A "$temp/assets" -I "$sdk" --manifest android/AndroidManifest.xml --java "$temp/gen" -o "$temp/base.apk" "$temp/res.zip"
javac --release 17 -classpath "$sdk:$out/zxing.jar" -d "$temp/classes" "$temp/gen/dev/nearclip/phone/R.java" android/src/dev/nearclip/phone/*.java
jar cf "$temp/classes.jar" -C "$temp/classes" .
"$tools/d8" --min-api 33 --lib "$sdk" --output "$temp" "$temp/classes.jar" "$out/zxing.jar"
(cd "$temp" && zip -q base.apk classes.dex)
"$tools/zipalign" -f 4 "$temp/base.apk" "$temp/aligned.apk"
ks="${ANDROID_KEYSTORE:-$out/debug.jks}"
ks_pass="${ANDROID_KEYSTORE_PASSWORD:-android}"
ks_alias="${ANDROID_KEY_ALIAS:-debug}"
key_pass="${ANDROID_PASSWORD:-${ANDROID_KEY_PASSWORD:-$ks_pass}}"
if [[ ! -f "$ks" ]]; then
  keytool -genkeypair -alias "$ks_alias" -keyalg RSA -keysize 2048 -keystore "$ks" -storepass "$ks_pass" -keypass "$key_pass" -validity 3650 -dname "CN=NearClip Local Debug"
fi
"$tools/apksigner" sign --ks "$ks" --ks-key-alias "$ks_alias" --ks-pass "pass:$ks_pass" --key-pass "pass:$key_pass" --out "$out/NearClip-debug.apk" "$temp/aligned.apk"
"$tools/apksigner" verify --verbose "$out/NearClip-debug.apk"
