# NearClip walkthrough

The [12-second video](two-macs.mp4) and [README animation](two-macs.gif) combine footage from the walkthrough below with illustrated Macs, menu bars, shortcuts and a choreographed pointer. The mint outline follows the Mac under control. The [still image](nearclip-drop.png) shows the result with reduced motion.

The [40-second film with sound](nearclip-connected.mp4) and the [silent preview](nearclip-connected.gif) show the same steps in NearClip 0.4.4, build 79.

| Start | In the film |
| --- | --- |
| 0:00 | Choose a nearby Mac and compare the pairing codes |
| 0:05 | Find the paired Mac and choose Find Mac Again from the menu bar |
| 0:11 | Copy a line in TextEdit and paste it into a draft on the other Mac |
| 0:19 | Press ⌃⌥2 to control the right Mac |
| 0:24 | Pick up Tidepool.png in Finder and drag it back into the draft on the left |
| 0:34 | Press ⌥Esc to return control and open Preferences |

## How it was made

NearClip build 79 rendered the pairing and Preferences screens with sample device names. The menu excerpt shows commands read from the running build 79 menu while two local test peers were connected. The Finder, TextEdit, and draft scenes reuse the original recordings. The two displays and pointer path were composed on one Mac.

The attachment scene uses a local WebKit draft. NearClip's native drop test delivered the 720 × 480 PNG to that draft. The draft checked its bytes against the original and captured the attachment. The sending peer received the matching `appAccepted` result. The draft stayed local.

The [original score](soundtrack.py) uses synthesized notes and percussion. Run `python3 soundtrack.py` to generate the 40-second stereo WAV. The MP4 includes the score. The README preview plays silently.
