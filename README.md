# NearClip

Share a mouse, keyboard and clipboard across your Macs and Windows PCs. Copy a screenshot on one computer and paste it into a chat on the other. Send files directly over your local network.

NearClip is free and ad-free. Transfers are encrypted. NearClip keeps no clipboard history. You can use different Apple accounts on the two Macs.

## Download

| Computer / Device | Download | Requirements |
| --- | --- | --- |
| Mac | [**NearClip for Mac (.dmg)**](https://github.com/iyk2h/nearclip-releases/releases/download/v0.4.4-build104/NearClip-0.4.4-build104-macOS.dmg) · [Build 104 notes](https://github.com/iyk2h/nearclip-releases/releases/tag/v0.4.4-build104) | macOS 13 or later · Apple silicon or Intel |
| Windows PC | [**NearClip for Windows (.exe)**](https://github.com/iyk2h/nearclip-releases/releases/download/windows-preview/NearClip.exe) · [Preview notes and SHA-256](https://github.com/iyk2h/nearclip-releases/releases/tag/windows-preview) | Windows 10 or 11 · x64 · Preview |
| Android (experimental) | [**NearClip for Android (.apk)**](https://github.com/iyk2h/nearclip-releases/releases/download/android-preview/NearClip-Android.apk) · [Android setup guide](android/README.md) | Android 13 or later |

**Mac:** Open the DMG, drag NearClip to **Applications**, then open it there. The beta is self-signed. See the [first-launch guide](docs/TROUBLESHOOTING.md#macos-blocks-the-first-launch) if macOS blocks it.

**Windows:** Save `NearClip.exe` in a local folder you can write to. Check its SHA-256 against the preview notes, then run it as a standard user. The portable EXE has no Windows publisher signature. It includes the .NET runtime.

## Connect your computers

Put your computers on the same trusted network. Wi-Fi and Ethernet work together if the devices can reach each other. Pair each computer once. NearClip keeps the connections open while you work. The main window lists your saved computers.

**Using three computers?** Pair both neighbors with the middle Mac. Select each neighbor and set its side under **Screen Layout**. Move through either edge to control the computer on that side. If two computers share an edge, choose one in the device list first. Return control and finish transfers before changing the destination. Windows connects to Macs and uses **Control Mac** for outgoing control.

**From a second Mac to Windows.** With exactly one Mac and one PC paired to the middle Mac, enable Mouse & Keyboard on both connections. On the middle Mac (build 100 or later), open the menu bar and choose **Allow [Mac] to control [PC] through this Mac**. Enable this only for a pair you trust. The PC receives input over its existing connection to the middle Mac. Pairing a replacement device requires fresh permission.

From the outside Mac, move across the middle Mac and push through the opposite edge. Move back through the PC’s entry edge to return one screen, or press **⌥Esc** on the original Mac to return all the way. Windows applies its keyboard mapping once. This route carries pointer and keyboard input only. Numbered shortcuts still refer to the selected pair.

**Clipboard.** By default, a copy goes to the selected computer. To share with the entire group, open **Preferences → Privacy** on the middle Mac and enable **Share the clipboard with all connected devices**. This also forwards new copies received from one device to the others. On Windows, enable Clipboard for each participating Mac. Choose **Share clipboard with all enabled Macs** in Preferences only if you want the PC to relay copies too.

**Keyboard.** Set incoming keys on the receiving computer. On Mac, select the device and open **Settings → Shortcuts → Keyboard mapping**. On Windows, select the Mac and open **Preferences → Keyboard mapping**. Mac-to-Mac keys stay the same by default. With Mac build 99 and Windows Preview 12, Mac Command maps to Ctrl, Option to Alt, and Control to Windows. In the other direction, Ctrl maps to Command, Alt to Option, and Windows to Control. The operating system can reserve some key combinations.

With the default keyboard mapping, press **⌘⇧3** on the controlling Mac to save a full-screen capture on Windows. **⌘⇧4** and **⌘⇧5** open the Windows snipping overlay. Windows controls where captures are saved. In **Control Mac**, press **Ctrl+Shift+3**, **4**, or **5** to use the Mac’s own screenshot shortcuts.

### Mac + Windows

1. On the Mac, open the NearClip menu and choose **Pair a Device…** or **Add Device…**.
2. Leave the Windows main window open and choose **Pair with** your Mac there. If the Mac is missing, enter the address shown under **Nearby computers** on the Mac, then click **Pair** on Windows. If Windows already has a paired Mac, click **Add Mac…** to enter an address. **Search Again** on Mac renews the invitation without disconnecting other devices.
3. Check that the six digits match and confirm on both screens. Enable **Clipboard** on Windows and try copying text in either direction.
4. For pointer control, turn on **Mouse & Keyboard** on both computers. Move through the shared edge from the Mac. From Windows, click **Control Mac** and keep the control window in focus. Press **Esc** to return to Windows.

[Windows guide](windows/README.md) · [File transfers and controls](windows/README.md#try-it) · [Connection logs](windows/README.md#troubleshooting)

### Mac + Mac

1. Open NearClip on both Macs and allow local network access. Click **Connect** next to the other Mac. Confirm on both screens if the six digits match.
2. Copy text or an image with **⌘C** and paste on the other Mac with **⌘V**. For a screenshot, press **⌃⇧⌘4** and select an area.
3. Turn on **Mouse & Keyboard** on both Macs. In **Screen Layout**, arrange the screens to match your desk. Drag a file from Finder through the shared edge to a folder on the other Mac.

[![Pair two Macs, find the connected Mac in the menu bar, and drag a Finder image into a draft on the other screen.](docs/media/nearclip-connected.gif?v=79)](https://raw.githubusercontent.com/iyk2h/nearclip/main/docs/media/nearclip-connected.mp4)

*Mac demo · 40 seconds · Build 79. Select the preview for the 1080p video with sound.*

## Update NearClip

Open **Preferences → Check for Updates** on each computer. On Windows Preview 1–3, quit NearClip and replace the EXE once using the Windows download above. Preview 3 can detect an update but fail to install it.

<details>
<summary>Mac-to-Mac shortcuts, file limits and preferences</summary>

Use the NearClip menu bar icon to see which Mac is connected. If it shows **Offline**, choose **Find Mac Again**. Choose **Open NearClip…** to see the sharing controls. Click **Send Now** to share something you copied before connecting.

### Pointer and keyboard

Allow Accessibility and Input Monitoring when prompted.

With build 89 or later on both Macs, **Screen Layout** shows all displays at the same scale. Click a display to choose its exposed edge. Drag either Mac up or down to match your desk. The pointer and files cross only along the teal marks. To rearrange displays on the same Mac, use **System Settings → Displays**.

| Action | How |
| --- | --- |
| Move the pointer and type | Push the pointer through the shared edge. Press **⌥Esc** to bring it back, or **⌃⌥Esc** to turn off input sharing. |
| Switch Macs by number | Press **⌃⌥1** for the left Mac or **⌃⌥2** for the right. The pointer stays where you left it on that Mac. Change the shortcut in **Preferences → Shortcuts**. You can also record your own return and stop shortcuts there. |
| Switch desktops | Press **⌃←** or **⌃→**. On supported systems, use the three- or four-finger swipe set on the Mac with the trackpad. [Gesture compatibility](docs/GESTURES.md) |
| Type in a password field | With build 80 or later on both Macs, shared keyboard input stays active during Secure Input on the receiving Mac where macOS allows posted events. If a protected system prompt blocks remote typing, use the keyboard on the Mac showing it. |

Mouse, keyboard, and gesture sharing are beta features.

### Files

**Drag one file.** With mouse sharing on, drag a file from Finder across the screen edge. Drop it into a folder or a chat that accepts attachments. You can also pick up a file on the other Mac and bring it back. The original stays in place. Chat apps set their own size limits.

**Send several items.** Choose **Send File…** and select up to 256 files or folders. NearClip sends them in order and packages each folder as a ZIP. Choose a destination and click **Receive** for each item. You can use the shared mouse and keyboard to do this. To retry only the items that did not arrive, choose **Retry Unsent Items…** in the menu bar.

**Track a transfer.** Keep working while the file transfers. The menu bar icon shows progress. Open the menu for the percentage or an error message. Transfers of 16 MiB or more also show a brief size hint when they take longer than half a second.

**After a disconnect.** Keep both apps open and reconnect within ten minutes. With build 85 or later on both Macs, NearClip can resume an accepted file transfer, including a Finder drop. If a chat drop loses its target, drag the verified file from NearClip’s **Files** section into the chat. NearClip never repeats an attachment automatically. Image previews use a separate channel and cannot resume.

Both Macs need build 81 or later for files over 2 GiB. Clipboard sharing has separate limits of 20 MiB for automatic sharing and 128 MiB for **Send Now**.

### Preferences and crash reports

Open **Preferences** with **⌘,**. Choose **General → Language** for English or Korean, then reopen NearClip. For automatic updates, turn on **Install updates when idle** on each Mac. When connected, both Macs must support idle updates (build 64 or later) and be idle for five minutes. NearClip waits for file transfers to finish.

To report a crash, open **Preferences → Privacy → Review Crash Report**. Review the summary, then open a GitHub draft if you want to share it. Turn on menu bar reminders to see new reports after a restart. [Crash report details](SECURITY.md#crash-reports)

</details>

## Help and feedback

[Troubleshooting](docs/TROUBLESHOOTING.md) · [Report a problem in English or Korean](https://github.com/iyk2h/nearclip-releases/issues/new?template=beta-feedback.yml) · [Security](SECURITY.md) · [Test results](docs/VALIDATION.md) · [Build from source](docs/DEVELOPMENT.md)

## License

You can use NearClip for free at home and at work. You need permission to redistribute or resell it. See the [license](LICENSE) for copying and backup rights. Earlier MIT releases keep their original terms. [Third-party notices](THIRD_PARTY_NOTICES.md)
