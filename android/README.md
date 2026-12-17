# NearClip for Android (experimental)

Use a Mac running build 104 from this branch to control an unlocked Android 13 or newer phone on the same private IPv4 network. USB is optional for development. Input travels over the LAN.

1. Open NearClip on the phone and review the accessibility service description. Enable NearClip in Android accessibility settings if you want to allow input.
2. Choose **Android QR Code** under **Add Device** in Mac build 104, or **Connect Android…** from the Mac menu bar. Scan the two-minute QR code with **Scan Mac QR Code** in NearClip. Keep the code private. Confirm the connection on the phone.
3. Press **Control–Option–3** to switch between the Mac and the connected phone. Adjust **Pointer speed** in the main window (0.25× to 3×). Click **Control Android** in the Mac window or menu bar, click the phone in Screen Layout, or push through the middle third of the chosen screen edge (top by default).
4. Supported controls: click/long-press/drag, vertical & horizontal scroll, right-click or `⌘[` / `⌘←` for Back, `⌘1` (`⌘H`) Home, `⌘2` Recents, `⌘3` Notifications, `⌘4` Quick Settings, arrow keys, `⌘A`/`⌘C`/`⌘X`/`⌘V` (pastes Mac clipboard)/`⌘Z`/`⌘⇧Z`, Korean IME composition, and password fields on your paired phone.
5. Press **Esc** to return to the Mac. Disconnect anytime inside the NearClip Android app, from the silent status bar notification, from the Mac menu bar, or by locking the phone.

The phone requests camera access to decode the QR locally. The accessibility service dispatches gestures and edits focused text without reading the window hierarchy. There is no screen mirror, persistent pairing, or file transfer on this path.

## Development

On macOS set `JAVA_HOME` to a JDK 17 installation, `ANDROID_JAR` to the Android 35 platform `android.jar`, and `ANDROID_BUILD_TOOLS` to the SDK build-tools directory. Run `bash android/build.sh` from the repository root. Install the locally signed debug APK with `adb install -r build/android/NearClip-debug.apk` on an authorized test device.

Run `bash android/test.sh` with Xcode command line tools and JDK 17 to check the Swift and Java wire format, authentication proof, replay and tamper rejection, and invalid invitations.

QR decoding uses [ZXing Core 3.5.3](https://github.com/zxing/zxing) under the [Apache License 2.0](assets/ZXing-LICENSE.txt).
