# NearClip file compatibility kit

Build 87. The shipping app still runs on macOS. This directory contains an independent encoder, a fixed encrypted test vector, and an offline QR experiment. No phone or Windows app is included.

## Run the checks

Run `node protocol/interop.mjs` from the repository root on Windows, macOS or Linux with Node 20 or later. The script regenerates the encrypted frames in memory and compares them with [file-v1.json](file-v1.json). Run `bash test.sh build --files` on macOS to decode those frames with the app's Swift types. The fixed test key and deterministic nonces in this fixture are for tests only.

## First client milestone

| Platform | First operation | Acceptance check |
| --- | --- | --- |
| Windows | Pick a file and receive it in a chosen directory | Reject reserved names, drive prefixes, streams and traversal. Preserve an existing destination. |
| Android | Open a document through the system picker and send it in the foreground | Handle a content URI with no filesystem path. Stage a bounded private copy if its size is unknown. |
| iPhone and iPad | Send a selected file from Files and export a verified copy | Keep access to the selected document for the operation. Handle suspension and cancellation. |

Implement file-only consent separately from permanent Mac pairing. Do not pass a file invitation into the regular clipboard session. No input permission, trackpad mapping, background operation or account is required for the first milestone. A full device install must pass the fixture and a two-way test with a Mac before the platform is advertised.

## Wire fixture

1. Read a four-byte unsigned big-endian length followed by that many bytes. Reject zero or lengths above 29 MiB before allocating. This fixture begins after hello exchange with a synthetic 32-byte session secret.
2. Sort the two hello objects by their device UUID strings. Encode each separately as compact UTF-8 JSON with sorted keys and escaped forward slashes, as in Swift JSONEncoder. Hash the UTF-8 string `NearClip session v1` followed directly by both objects with SHA-256. Use this digest as HKDF-SHA256 salt. The info is `NearClip sender:` followed by the sender's device UUID. Derive 32 bytes per direction.
3. The encrypted frame contains a 12-byte nonce, AES-256-GCM ciphertext and a 16-byte tag. Verify the tag before parsing. Require sequence numbers starting at one and increasing by one in each direction.
4. A JSON envelope has a kind and sequence. A feature envelope has base64 data containing a JSON feature packet. Negotiate the intersection of capabilities. The four frames show only the sender direction. A real sender waits for acceptance, block receipts and final completion.
5. A binary envelope begins with byte zero and an unsigned 64-bit big-endian sequence. A two-byte big-endian length precedes a 1–512 byte JSON header. The remaining bytes are a block of 1–262144 bytes. Use exact 64-bit byte offsets. Reject unsupported offsets instead of rounding them.
6. The receiver checks sequence, transfer ID, contiguous offsets and available space. Acknowledge only after writing a block. Verify the total length and SHA-256, then publish without overwriting and send completion. A file receipt does not imply a chat upload.

## Optional file compression

When both peers advertise `binary-bulk-v1` and `file-lz4-raw-v1`, bit 15 of the header length can mark a compressed file block. The low 15 bits still count only JSON metadata bytes. After the header, read the original length as a big-endian UInt32 (4096–262144 bytes), then one raw LZ4 block. The compressed body including the length must save at least one eighth of the original length, rounded down. Reject the flag on clipboard blocks or without negotiation. Bound decompression and require the exact original size. Compute offsets, acknowledgements, resume state and SHA-256 over original bytes. Plain blocks can appear anywhere in the stream.

Run `NearClipTests --large-transfer` and repeat with `--noise` for a comparison with incompressible data. Both tests use loopback and transfer a 128 MiB clipboard alongside a file just over 2 GiB.

## Resume

On two supporting peers, a manual offer carries `bulk=true` and `resumable=true`. The recipient opts in with the same flags after choosing a destination. On reconnect, the sender repeats the offer with the same UUID and `continuation=true`. The receiver returns an acceptance with the continuation flag, its contiguous offset and SHA-256 prefix digest. Match an outstanding checkpoint before continuing. Never replay a drag into a chat. State lasts at most ten minutes per interruption in the running app. If either process exits, start a new transfer.

## QR experiment

[SingleFileInvite.swift](SingleFileInvite.swift) is compiled into the tests only. A two-minute QR carries an independent random secret, a version and one transfer ID. The prototype checks a challenge proof and consumes the grant once. It has no listener, network route, camera scanner or UI in the app. Do not log the QR or put its contents in a web URL. Before enabling it, implement authenticated endpoint discovery, bind confirmation to the encrypted session and selected file, and test two simultaneous claimants. A scan must never grant access to the ordinary paired-device channel.
