# NearClip

Use one mouse and keyboard with two Macs on the same local network. Copy text or images between them, or drag a file from one screen to the other. The Macs can use different Apple accounts.

NearClip is free and ad-free. It encrypts transfers and keeps no clipboard history.

[**Download NearClip for Mac**](https://github.com/iyk2h/nearclip/releases/download/v0.4.4-build77/NearClip-0.4.4-build77-macOS.dmg) · [Release notes](https://github.com/iyk2h/nearclip/releases) · macOS 13 or later · Apple silicon and Intel

[![NearClip on two Macs. Copy a line of text, switch to the right Mac, then drag a Finder image back into the draft on the left.](docs/media/nearclip-connected.gif?v=77)](https://raw.githubusercontent.com/iyk2h/nearclip/main/docs/media/nearclip-connected.mp4)

*40 seconds · Build 77. Select the preview to download the 1080p video with sound.*

## Install and pair

1. On each Mac, open the DMG, drag **NearClip** into **Applications**, and open it there. The beta is self-signed. If macOS blocks it, follow the [first-launch guide](docs/TROUBLESHOOTING.md#macos-blocks-the-first-launch).
2. Connect both Macs to the same Wi-Fi or Ethernet network. Allow local network access when prompted. Click **Connect** next to the other Mac. If the six digits match, confirm on both screens.
3. Copy text or an image with **⌘C** and paste it on the other Mac with **⌘V**. To share something you copied before connecting, click **Send Now**.

To share a screenshot, press **⌃⇧⌘4**, select an area, and paste on the other Mac.

## Use the other Mac

Turn on **Mouse & Keyboard** on both Macs. Allow Accessibility and Input Monitoring when prompted. Open **Screen Layout** and drag the displays into the same order as the Macs on your desk.

| Action | How |
| --- | --- |
| Move the pointer and type | Push the pointer through the shared edge. Press **⌥Esc** to bring it back, or **⌃⌥Esc** to turn off input sharing. |
| Switch Macs by number | Press **⌃⌥1** for the left Mac or **⌃⌥2** for the right. The pointer stays where you left it on that Mac. Change the shortcut in **Settings → Keyboard shortcuts**. You can also record your own return and stop shortcuts there. |
| Switch desktops | Press **⌃←** or **⌃→**. On supported systems, use the three- or four-finger swipe set on the Mac with the trackpad. [Gesture compatibility](docs/GESTURES.md) |
| Type in a password field | Try the shared keyboard in Safari or Chrome. For a macOS system password prompt, use the keyboard on the Mac showing it. |

Mouse, keyboard, and gesture sharing are beta features.

## Send a file

Click **Send File…** and choose a file up to 2 GiB. The other Mac asks where to save it.

With mouse sharing on, you can also drag a Finder file across the screen edge into a folder or a chat that accepts attachments. To bring a file back, pick it up in the other Mac’s Finder and keep holding the mouse button as you cross back. The original stays in place.

Images can show a thumbnail while you drag. Release to send the original. If a chat declines a drop, drag the filename from NearClip’s **Files** section into the chat. Videos follow the same steps and the chat’s attachment limit still applies.

## Settings and updates

Open **Settings → Language** for English or Korean, then reopen NearClip. For automatic updates, turn on **Install updates when idle** on each Mac. When connected, both Macs must support idle updates (build 64 or later) and be idle for five minutes. NearClip waits for file transfers to finish. You can also update manually in **Settings**.

[Troubleshooting](docs/TROUBLESHOOTING.md) · [Report a problem in English or Korean](https://github.com/iyk2h/nearclip/issues/new?template=beta-feedback.yml) · [Security](SECURITY.md) · [Test results](docs/VALIDATION.md) · [Build from source](docs/DEVELOPMENT.md) · [MIT license](LICENSE)
