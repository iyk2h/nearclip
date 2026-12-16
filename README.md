# NearClip

Use one mouse and keyboard with two Macs on the same local network. Copy text or images between them, or drag a file from one screen to the other. The Macs can use different Apple accounts.

NearClip is free and ad-free. It encrypts transfers and keeps no clipboard history.

[**Download NearClip for Mac**](https://github.com/iyk2h/nearclip/releases/download/v0.4.4-build92/NearClip-0.4.4-build92-macOS.dmg) · [Release notes](https://github.com/iyk2h/nearclip/releases) · macOS 13 or later · Apple silicon and Intel

[**Download for Windows x64**](https://github.com/iyk2h/nearclip/releases/download/windows-preview/NearClip.exe) · [Pair a PC with a Mac](windows/README.md) · Preview

[![Pair two Macs, find the connected Mac in the menu bar, and drag a Finder image into a draft on the other screen.](docs/media/nearclip-connected.gif?v=79)](https://raw.githubusercontent.com/iyk2h/nearclip/main/docs/media/nearclip-connected.mp4)

*40 seconds · Build 79. Select the preview to download the 1080p video with sound.*

## Install and pair

1. On each Mac, open the DMG, drag **NearClip** into **Applications**, and open it there. The beta is self-signed. If macOS blocks it, follow the [first-launch guide](docs/TROUBLESHOOTING.md#macos-blocks-the-first-launch).
2. Connect both Macs to the same Wi-Fi or Ethernet network. Allow local network access when prompted. Click **Connect** next to the other Mac. If the six digits match, confirm on both screens.
3. Copy text or an image with **⌘C** and paste it on the other Mac with **⌘V**. To share something you copied before connecting, click **Send Now**.

Starting with build 79, the pairing window closes after the Macs connect. Open the NearClip menu bar icon to see which Mac is connected. If it shows **Offline**, choose **Find Mac Again**. **Pair Another Mac…** replaces your saved Mac after you confirm on both Macs. **Forget Paired Mac…** stops sharing until you pair again. Choose **Open NearClip…** to see the sharing controls.

To share a screenshot, press **⌃⇧⌘4**, select an area, and paste on the other Mac.

## Use the other Mac

Turn on **Mouse & Keyboard** on both Macs. Allow Accessibility and Input Monitoring when prompted. Open **Screen Layout** and drag the two Macs into desk order.

With build 89 or later on both Macs, **Screen Layout** shows all displays at the same scale. Click a display to choose its exposed edge. Drag either Mac up or down to match your desk. The pointer and files cross only along the teal marks. To rearrange displays on the same Mac, use **System Settings → Displays**.

| Action | How |
| --- | --- |
| Move the pointer and type | Push the pointer through the shared edge. Press **⌥Esc** to bring it back, or **⌃⌥Esc** to turn off input sharing. |
| Switch Macs by number | Press **⌃⌥1** for the left Mac or **⌃⌥2** for the right. The pointer stays where you left it on that Mac. Change the shortcut in **Preferences → Shortcuts**. You can also record your own return and stop shortcuts there. |
| Switch desktops | Press **⌃←** or **⌃→**. On supported systems, use the three- or four-finger swipe set on the Mac with the trackpad. [Gesture compatibility](docs/GESTURES.md) |
| Type in a password field | With build 80 or later on both Macs, shared keyboard input stays active during Secure Input on the receiving Mac where macOS allows posted events. If a protected system prompt blocks remote typing, use the keyboard on the Mac showing it. |

Mouse, keyboard, and gesture sharing are beta features.

## Send files

**Drag one file.** With mouse sharing on, drag a file from Finder across the screen edge. Drop it into a folder or a chat that accepts attachments. You can also pick up a file on the other Mac and bring it back. The original stays in place. Chat apps set their own size limits.

**Send several items.** Choose **Send File…** and select up to 256 files or folders. NearClip sends them in order and packages each folder as a ZIP. Choose a destination and click **Receive** for each item. You can use the shared mouse and keyboard to do this. To retry only the items that did not arrive, choose **Retry Unsent Items…** in the menu bar.

**Track a transfer.** Keep working while the file transfers. The menu bar icon shows progress. Open the menu for the percentage or an error message. Transfers of 16 MiB or more also show a brief size hint when they take longer than half a second.

**After a disconnect.** Keep both apps open and reconnect within ten minutes. With build 85 or later on both Macs, NearClip can resume an accepted file transfer, including a Finder drop. If a chat drop loses its target, drag the verified file from NearClip’s **Files** section into the chat. NearClip never repeats an attachment automatically. Image previews use a separate channel and cannot resume.

Both Macs need build 81 or later for files over 2 GiB. Clipboard sharing has separate limits of 20 MiB for automatic sharing and 128 MiB for **Send Now**.

## Preferences and updates

In build 78, open **Preferences** with **⌘,**. Earlier builds call this window **Settings**. Choose **General → Language** for English or Korean, then reopen NearClip. For automatic updates, turn on **Install updates when idle** on each Mac. When connected, both Macs must support idle updates (build 64 or later) and be idle for five minutes. NearClip waits for file transfers to finish. You can also update manually in **General**.

To report a crash, open **Preferences → Privacy → Review Crash Report**. Review the summary, then open a GitHub draft if you want to share it. Turn on menu bar reminders to see new reports after a restart. [Crash report details](SECURITY.md#crash-reports)

[Troubleshooting](docs/TROUBLESHOOTING.md) · [Report a problem in English or Korean](https://github.com/iyk2h/nearclip/issues/new?template=beta-feedback.yml) · [Security](SECURITY.md) · [Test results](docs/VALIDATION.md) · [Build from source](docs/DEVELOPMENT.md) · [MIT license](LICENSE)
