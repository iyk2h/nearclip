# NearClip for Android (experimental)

Use a Mac running build 104 from this branch to control an unlocked Android 13 or newer phone on the same private IPv4 network. USB is optional for development. Input travels over the LAN.

1. Open NearClip on the phone and review the accessibility service description. Enable NearClip in Android accessibility settings if you want to allow input.
2. Choose **Android QR Code** under **Add Device** in Mac build 104, or **Connect Android…** from the Mac menu bar. Scan the two-minute QR code with **Scan Mac code** in NearClip. Keep the code private. Confirm the connection on the phone.
3. Press **Control–Option–3** to switch between the Mac and the connected phone. The shortcut is available when no existing binding uses it. Adjust **Pointer speed** in the main window (0.25× to 3×). Click **Control Android** in the Mac window or menu bar, click the phone in Screen Layout, or push through the middle third of the chosen screen edge (top by default). Choose the display and edge in the Android row. The remaining edge stays available to computers. Shared borders between local displays are reserved for macOS. While you control Android, computer handoffs are suspended. Click to tap, scroll, or right-click to go back. Use the Mac input source for Korean. Composing text stays on the Mac until committed. Text entry depends on the Android editor. Password fields are excluded.
4. Press Esc to return to the Mac. Use **Stop** on the phone or **Disconnect Android** on the Mac to end the session. Locking the phone ends the session. Scan again to reconnect.

The phone requests camera access to decode the QR locally. The accessibility service can dispatch gestures and edit focused text. It does not request the window hierarchy. There is no screen mirror, persistent pairing, clipboard sync or file transfer on this path.

## Development

On macOS set JAVA_HOME to a JDK 17 installation, ANDROID_JAR to the Android 35 platform android.jar, and ANDROID_BUILD_TOOLS to the SDK build-tools directory. Run `bash android/build.sh` from the repository root. Install the locally signed debug APK with `adb install -r build/android/NearClip-debug.apk` on an authorized test device.

Run `bash android/test.sh` with Xcode command line tools and JDK 17 to check the Swift and Java wire format, authentication proof, replay and tamper rejection, and invalid invitations. This does not exercise real gestures.

QR decoding uses [ZXing Core 3.5.3](https://github.com/zxing/zxing) under the [Apache License 2.0](assets/ZXing-LICENSE.txt).
