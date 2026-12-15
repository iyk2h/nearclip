# NearClip

Use one mouse and keyboard with two Macs on the same local network. Copy text or images between them, or drag a file from one screen to the other. The Macs can use different Apple accounts.

NearClip is free and ad-free. It encrypts transfers and keeps no clipboard history.

[**Download NearClip for Mac**](https://github.com/iyk2h/nearclip/releases/download/v0.4.4-build82/NearClip-0.4.4-build82-macOS.dmg) · [Release notes](https://github.com/iyk2h/nearclip/releases) · macOS 13 or later · Apple silicon and Intel

[![Pair two Macs, find the connected Mac in the menu bar, and drag a Finder image into a draft on the other screen.](docs/media/nearclip-connected.gif?v=79)](https://raw.githubusercontent.com/iyk2h/nearclip/main/docs/media/nearclip-connected.mp4)

*40 seconds · Build 79. Select the preview to download the 1080p video with sound.*

## Install and pair

1. On each Mac, open the DMG, drag **NearClip** into **Applications**, and open it there. The beta is self-signed. If macOS blocks it, follow the [first-launch guide](docs/TROUBLESHOOTING.md#macos-blocks-the-first-launch).
2. Connect both Macs to the same Wi-Fi or Ethernet network. Allow local network access when prompted. Click **Connect** next to the other Mac. If the six digits match, confirm on both screens.
3. Copy text or an image with **⌘C** and paste it on the other Mac with **⌘V**. To share something you copied before connecting, click **Send Now**.

Starting with build 79, the pairing window closes after the Macs connect. Open the NearClip menu bar icon to see which Mac is connected. If it shows **Offline**, choose **Find Mac Again**. **Pair Another Mac…** replaces your saved Mac after you confirm on both Macs. **Forget Paired Mac…** stops sharing until you pair again. Choose **Open NearClip…** to see the sharing controls.

To share a screenshot, press **⌃⇧⌘4**, select an area, and paste on the other Mac.

## Use the other Mac

Turn on **Mouse & Keyboard** on both Macs. Allow Accessibility and Input Monitoring when prompted. Open **Screen Layout** and drag the displays into the same order as the Macs on your desk.

| Action | How |
| --- | --- |
| Move the pointer and type | Push the pointer through the shared edge. Press **⌥Esc** to bring it back, or **⌃⌥Esc** to turn off input sharing. |
| Switch Macs by number | Press **⌃⌥1** for the left Mac or **⌃⌥2** for the right. The pointer stays where you left it on that Mac. Change the shortcut in **Preferences → Shortcuts**. You can also record your own return and stop shortcuts there. |
| Switch desktops | Press **⌃←** or **⌃→**. On supported systems, use the three- or four-finger swipe set on the Mac with the trackpad. [Gesture compatibility](docs/GESTURES.md) |
| Type in a password field | With build 80 or later on both Macs, shared keyboard input stays active during Secure Input on the receiving Mac where macOS allows posted events. If a protected system prompt blocks remote typing, use the keyboard on the Mac showing it. |

Mouse, keyboard, and gesture sharing are beta features.

## Send a file

Click **Send File…** and choose a file. The other Mac asks where to save it.

With build 83 on the receiving Mac, you can still move the pointer between screens while the save dialog is open. Use the receiving Mac’s own mouse or keyboard to choose a destination and confirm. Remote clicks, typing and gestures on that Mac are blocked during approval.

In build 82, you can choose up to 256 items in **Send File…**. NearClip sends them in order and turns each folder into a ZIP. Approve each item on the receiving Mac. To retry a failed or interrupted selection, open the menu bar and choose **Retry Unsent Items…**.

If both Macs run build 82, a manually accepted transfer can resume after a brief network interruption. Keep both apps open and reconnect within ten minutes. Dragged items still travel one at a time. NearClip never repeats a drop into an app after reconnecting.

With build 81 or later on both Macs, you can send files larger than 2 GiB if the destination has enough space. NearClip automatically shares clipboard items up to 20 MiB. For larger text or images, click **Send Now** to share up to 128 MiB.

With mouse sharing on, you can also drag a Finder file across the screen edge into a folder or a chat that accepts attachments. To bring a file back, pick it up in the other Mac’s Finder and keep holding the mouse button as you cross back. The original stays in place.

Images can show a thumbnail while you drag. Release to send the original. If a chat declines a drop, drag the filename from NearClip’s **Files** section into the chat. Videos follow the same steps and the chat’s attachment limit still applies.

## Preferences and updates

In build 78, open **Preferences** with **⌘,**. Earlier builds call this window **Settings**. Choose **General → Language** for English or Korean, then reopen NearClip. For automatic updates, turn on **Install updates when idle** on each Mac. When connected, both Macs must support idle updates (build 64 or later) and be idle for five minutes. NearClip waits for file transfers to finish. You can also update manually in **General**.

To report a crash, open **Preferences → Privacy → Review Crash Report**. Review the summary, then open a GitHub draft if you want to share it. Turn on menu bar reminders to see new reports after a restart. [Crash report details](SECURITY.md#crash-reports)

[Troubleshooting](docs/TROUBLESHOOTING.md) · [Report a problem in English or Korean](https://github.com/iyk2h/nearclip/issues/new?template=beta-feedback.yml) · [Security](SECURITY.md) · [Test results](docs/VALIDATION.md) · [Build from source](docs/DEVELOPMENT.md) · [MIT license](LICENSE)
