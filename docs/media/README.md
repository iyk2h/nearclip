# NearClip walkthrough

The [40-second film with sound](nearclip-connected.mp4) and the [silent preview](nearclip-connected.gif) show the same steps in NearClip 0.4.4, build 77.

| Start | In the film |
| --- | --- |
| 0:00 | Two paired Macs on the local network |
| 0:05 | Match the screen order to the desk |
| 0:11 | Copy a line in TextEdit and paste it into a draft on the other Mac |
| 0:19 | Press ⌃⌥2 to control the right Mac |
| 0:24 | Pick up Tidepool.png in Finder and drag it back into the draft on the left |
| 0:34 | Press ⌥Esc to return control and see where to change the shortcuts |

## How it was made

The connection, layout, and keyboard shortcut screens come from build 77 in English with sample device names. Finder and TextEdit show a local PNG and document made for the film. The two displays, pointer path, and clipboard sequence were composed on one Mac.

The attachment scene uses a local WebKit draft. NearClip's native drop test delivered the 720 × 480 PNG to that draft. The draft checked its bytes against the original and captured the attachment. The sending peer received the matching `appAccepted` result. The draft stayed local.

The [original score](soundtrack.py) uses synthesized notes and percussion. Run `python3 soundtrack.py` to generate the 40-second stereo WAV. The MP4 includes the score. The README preview plays silently.
