<p align="center">
  <img src="docs/media/nearclip-icon.png" width="84" alt="">
</p>
<h1 align="center">NearClip</h1>
<p align="center">
  <strong>One mouse and keyboard for the computers on your desk.</strong><br>
  Move across screens, paste between computers and drag files from one Mac to another.
</p>
<p align="center">
  <a href="https://github.com/iyk2h/nearclip/releases/download/v0.5.7-build112/NearClip-0.5.7-build112-macOS.dmg"><strong>Download for Mac</strong></a> &nbsp; · &nbsp;
  <a href="https://github.com/iyk2h/nearclip/releases/download/windows-preview/NearClip.exe">Windows preview</a> &nbsp; · &nbsp;
  <a href="https://github.com/iyk2h/nearclip/releases/download/android-preview/NearClip-Android.apk">Android preview</a>
</p>

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/media/nearclip-drop.png">
  <img width="100%" src="docs/media/nearclip-drag.gif" alt="A pointer drags Tidepool.png from Finder on the right Mac into a draft on the left. The original stays in Finder.">
</picture>
<p align="center"><sub>Drag from Finder on the right Mac. Drop into the draft on the left. &nbsp; · &nbsp; <a href="docs/media/README.md">How we filmed it</a></sub></p>

<p align="center">
  Free and open source &nbsp; · &nbsp; No ads &nbsp; · &nbsp; No account &nbsp; · &nbsp; Local network
</p>
<p align="center">
  <a href="#quick-start">Quick start</a> &nbsp; / &nbsp;
  <a href="#demo">Demo</a> &nbsp; / &nbsp;
  <a href="docs/USAGE.md">User guide</a> &nbsp; / &nbsp;
  <a href="https://github.com/iyk2h/nearclip/releases">Releases</a> &nbsp; / &nbsp;
  <a href="https://github.com/iyk2h/nearclip/issues/new/choose">Feedback</a>
</p>

## Quick start

Start with a Mac and install NearClip on each device you want to use. Keep them on the same trusted local network. Wi-Fi and Ethernet can share a network.

| Device | Requirements | What you can do |
| :--- | :--- | :--- |
| [Mac](docs/USAGE.md) · Beta | macOS 13+, Apple silicon or Intel | Share input, sync text and images, drag files between Macs and resume interrupted transfers. |
| [Windows](windows/README.md) · Preview | Windows 10 or 11, x64 | Control a PC from your Mac, remap keys and share files. Keep the control window focused to drive the Mac from Windows. |
| [Android](android/README.md) · Preview | Android 13+ | Scan a QR code, then use your Mac to tap, scroll and type on the unlocked phone. Watch the phone’s own screen. |

### Connect two Macs

1. **Pair.** Open NearClip on both Macs. Choose the other Mac and confirm that the six digits match on both screens. If you already have a pairing, choose **Add Device**.
2. **Arrange.** Turn on **Mouse & Keyboard** on both Macs. Grant the requested Accessibility and Input Monitoring permissions, then open **Screen Layout** and drag the screens into place.
3. **Move.** Push the pointer through the shared edge. Try copying a line of text on one Mac and pasting it on the other. Press **⌥ Esc** to bring the pointer home.

<p align="center">
  <img src="docs/media/desktop-preview.png" width="43%" alt="NearClip Devices window with a Mac selected, an offline PC and Android controls">
  &nbsp;
  <img src="docs/media/screen-layout.png" width="52%" alt="Screen Layout showing saved computers above the selected pair">
</p>
<p align="center"><sub>Mac app previews with sample devices</sub></p>

**Three computers on your desk?** A Mac can keep several connections open. The keyboard and pointer control one device at a time. Pair the two outside computers directly if you want to keep working while the middle Mac sleeps. [Direct connections and relay setup →](docs/USAGE.md#connect-your-computers)

## Demo

Pick up a screenshot in Finder, move back across the screen edge and drop it into a draft. If the app declines the drop, NearClip keeps the transferred file available for a manual retry.

[![Two Macs pair, share text and drag Tidepool.png into a draft](docs/media/nearclip-connected.gif)](https://raw.githubusercontent.com/iyk2h/nearclip/main/docs/media/nearclip-connected.mp4)

<p align="center"><sub>40 seconds · Mac build 79 · Earlier interface · <a href="docs/media/README.md">How we made the demo</a></sub></p>

## Under the hood

The Mac app uses Swift and AppKit, Windows uses C# and WPF, and Android uses Java and an accessibility service. All three share [protocol test fixtures](protocol/README.md).

- **Pointer latency.** A separate input connection keeps mouse events out of the file transfer queue. Compatible peers can also send [encrypted motion datagrams](Sources/MotionDatagram.swift).
- **File delivery.** NearClip tracks [file transfer](Sources/FileTransfer.swift) and [drop acceptance](Sources/FinderFileDrop.swift) separately. It never retries an attachment without your input.
- **Reconnection.** NearClip remembers the last working port so it can reconnect even if it misses a discovery announcement. [Reproduction and measurements](docs/VALIDATION.md)

<details>
<summary><strong>Build and test locally</strong></summary>

With Node.js 20+ and Xcode Command Line Tools installed, run these commands from the repository root on macOS.

```sh
node protocol/interop.mjs
bash test.sh
```

See the [development guide](docs/DEVELOPMENT.md) for build instructions.

</details>

## Security and feedback

NearClip is experimental and has not had an independent security audit. Read the [security notes](SECURITY.md) before enabling input sharing.

[Report a problem](https://github.com/iyk2h/nearclip/issues/new/choose) with both operating systems, app versions and the direction you were moving. Leave out pairing codes, device names and clipboard contents.

If NearClip makes your desk a little easier to use, a GitHub star helps others find it.

[MIT license](LICENSE) · [Third-party notices](THIRD_PARTY_NOTICES.md) · [Update feeds](updates/). Earlier downloads retain the license shipped with each build.
