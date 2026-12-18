# NearClip

I built NearClip to answer a question I kept running into at my desk. Could I pick up a screenshot on one Mac, pull it back to the other with the same mouse, and drop it straight into a draft?

[![Two Macs pair, share text and drag a screenshot from Finder into a draft](docs/media/nearclip-connected.gif)](https://raw.githubusercontent.com/iyk2h/nearclip-releases/main/media/nearclip-connected.mp4)

*Select the preview for the 40-second film with sound. It shows Mac build 79. The two screens were composited from recordings and app previews. [How the demo was made](docs/media/README.md)*

[Download NearClip](https://github.com/iyk2h/nearclip-releases#download) · [Set up a pair](docs/USAGE.md) · [Build locally](docs/DEVELOPMENT.md) · [Test notes](docs/VALIDATION.md)

## One keyboard, one active destination

NearClip runs on a local network without an account. A Mac can keep several peers connected. Only one device gets pointer and keyboard input at a time. The screen layout decides where the pointer goes when it crosses an edge.

| Pair | What I built | Where it stops |
| --- | --- | --- |
| Mac ↔ Mac | Edge switching, clipboard sync, Finder drops and resumable transfers | The receiving app decides whether to accept a drop. |
| Mac ↔ Windows | Keyboard mapping, pointer control, clipboard and file sharing | [Windows](windows/README.md) uses a focused control window for the return trip to Mac. |
| Mac → Android | QR pairing, pointer gestures and text entry over Wi-Fi | The [phone](android/README.md) must be unlocked. You look at its own screen. |

There is one experimental three-computer route. A middle Mac can relay input from a second Mac to a Windows PC with explicit permission. The two outer computers depend on that Mac staying connected. [Routing and permissions](docs/USAGE.md#connect-your-computers)

## Three bugs that shaped the design

**A large copy made the mouse feel slow.** File data and input have different timing needs. NearClip binds a separate input connection to the authenticated session. When both peers support it, pointer motion can also travel in encrypted datagrams. [Transport](Sources/Transport.swift) · [Motion packets](Sources/MotionDatagram.swift)

**The file arrived, but the draft was empty.** Receiving bytes and getting a drop accepted are separate events. NearClip checks the target at release and keeps a verified file available for a manual retry if the drop fails. It never repeats the attachment on its own. [Finder integration](Sources/FinderFileDrop.swift) · [Transfer state](Sources/FileTransfer.swift)

**Waking a Mac sometimes meant restarting the app.** I reproduced a missed discovery announcement using two local peers. The reconnect test now restarts one listener without sending a new discovery result. The other side has to find it using the port it learned earlier. [Reproduction and measurements](docs/VALIDATION.md)

## Inside the Mac app

<p align="center"><img src="docs/media/desktop-preview.png" width="480" alt="Mac sharing window with a paired phone, another Mac, clipboard activity and input controls"></p>

*Development preview with sample devices. The public build may have a different layout.*

The Mac client uses Swift and AppKit. Windows uses C# and WPF. Android uses Java and an accessibility service. A shared [protocol fixture](protocol/README.md) lets the implementations check the same encrypted file frames.

To run the protocol check with Node 20 or later and the Mac suite with Xcode Command Line Tools, use the repository root.

```sh
node protocol/interop.mjs
bash test.sh
```

The [security notes](SECURITY.md) describe pairing, permissions and what crosses the network. NearClip is experimental and has not had an independent security audit.

## License

NearClip is free for personal and internal business use. See the [license](LICENSE) for redistribution terms and the [third-party notices](THIRD_PARTY_NOTICES.md) for dependencies. Earlier MIT releases retain their original terms.
