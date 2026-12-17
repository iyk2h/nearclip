# NearClip for Windows · Preview 11

[Download NearClip.exe for Windows x64](https://github.com/iyk2h/nearclip/releases/download/windows-preview/NearClip.exe) · [Get the Mac app](https://github.com/iyk2h/nearclip/releases/download/v0.4.4-build97/NearClip-0.4.4-build97-macOS.dmg)

Run the unsigned, self-contained EXE as a standard user on Windows 10 or 11 x64. No installer or separate .NET download is required. Verify the SHA-256 against the release before running. In **Preferences**, turn on **Keep running in the system tray** to share after closing the window. Double-click the tray icon to reopen NearClip. Choose **Quit** to stop sharing.

## Updates

If you have Preview 1, 2 or 3, close it and replace it once using the download link above. Start NearClip from a folder you can write to. Keep the EXE on your local drive.

Preview 3 can find an update but fail to install it. In Preview 4 or later, open **Preferences → Check for Updates** and confirm the download to restart. The app checks a signed release manifest and verifies the EXE against its SHA-256. The portable EXE has no Windows publisher signature. Pairing stays on this PC. Preview 5 remembers your clipboard and input switches. Finish transfers and return control before installing.

## First connection

While searching, Windows broadcasts its computer name and a temporary ID on the LAN. The Mac responds with its name, device ID and pairing port only while pairing is open. Use a trusted network.

1. Put the PC and Mac on the same trusted LAN. On the Mac, choose **Add Device…** in the NearClip menu. Mac build 97 keeps earlier pairings.
2. Keep the Windows main window open. Preview 11 also searches while reconnecting to a saved Mac. With Mac build 97 and Windows Preview 11, the Mac lists the PC and Windows lists the Mac. Select the Mac on Windows. If it does not appear, click **Can't see your Mac?** on the Mac. Enter the displayed host and port in the Windows window and click **Pair** within two minutes. If the name does not resolve, use the Mac's LAN IP with the same port.
3. Compare all six digits. Approve on both screens only if they match. Windows saves the pairing under your current Windows account.
4. In Windows, select the features you want for this connection. Preview 5 restores these choices when you reconnect. To enter an address manually, right-click the tray icon and choose **Switch Mac → Add Mac…** to save another Mac. Choose a saved Mac from the same menu to switch. The PC keeps connections to your other saved Macs. Select a Mac for outgoing control and file transfers. In Preferences, set its keyboard mapping. Enable group clipboard sharing only if copies should reach every Mac with Clipboard enabled. To remove only the selected Mac, disconnect and choose **Forget Mac…**.

## Try it

- **Clipboard** — Enable **Clipboard**. Copy new text or a screenshot, then paste on the other computer. The limit is 20 MiB per item. Turn sync off before copying sensitive content. Apps do not always mark private items.
- **Mac to PC** — Enable **Mouse & Keyboard** on both devices. Open **Screen Layout** on either device. Drag the two screens into desk order or click **Swap Screens**. Push through the assigned edge. Return through the same edge.
- **Screenshots** — With the default keyboard mapping, press **⌘⇧3** on the controlling Mac to save a full-screen capture on Windows. **⌘⇧4** and **⌘⇧5** open the Windows snipping overlay. Windows controls where captures are saved. In **Control Mac**, press **Ctrl+Shift+3**, **4**, or **5** to use the Mac’s own screenshot shortcuts.
- **PC to Mac** — Click **Control Mac**. Keep the control window focused. Press **Esc** to return. Preview 5 supports multiple Windows displays and maps Mac Command to Windows Ctrl. Secure prompts, elevated apps and system shortcuts may not work.
- **Files** — Drag one regular file from Explorer to the left drop area or use **Send file…** on either device. Choose a new filename on receipt. The limit is 2 GiB. Interrupted transfers must restart.
- **Target a Mac app** — With input enabled, drop an Explorer file on the right area, move over a Finder folder or attachment field, and click once. Esc cancels before the click. The target app decides whether to accept the file. A saved file does not confirm attachment.
- **From Finder** — With input enabled, drag a file across the shared edge, release, and choose a Windows destination. Drag the received file from the NearClip window into another app.

## Troubleshooting

In Preview 11, **Activity** shows how many Macs were discovered and how many replied directly. If a Mac appears without a LAN reply, select it on the PC to initiate pairing.

Click **Activity** to see the connection stage, input state, and file progress. **Copy log** replaces the Windows clipboard. Logs stay in memory and omit typed characters, clipboard contents, filenames and pairing secrets. Check the log before sharing it.

If the Mac has changed address, reopen pairing on the Mac and use the new pairing address. The saved transfer port may differ from the pairing port. If the two-minute invitation expires, reopen it.

## Build

Use the .NET 8 SDK. Run the following commands from the repository root on Windows.

~~~powershell
dotnet publish windows/NearClip.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true -p:EnableCompressionInSingleFile=true -o dist
(Start-Process .\dist\NearClip.exe -ArgumentList '--self-test' -Wait -PassThru).ExitCode
~~~

A zero exit code means the packaged smoke tests passed. They do not exercise two physical devices.
