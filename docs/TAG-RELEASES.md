# Publishing NearClip

Push a new tag to the private source repository after merging and testing on main.
Manual workflow runs only build artifacts. Never put signing keys in the public repository.

| Target | Example tag | Required change |
| --- | --- | --- |
| macOS | `v0.5.3-build108` | Match both version fields in Info.plist and increase CFBundleVersion |
| Android | `android-v0.9` | Match versionName in android/AndroidManifest.xml and increase versionCode |

For example, after committing the corresponding version change on main:

```sh
git tag v0.5.3-build108
git push origin refs/tags/v0.5.3-build108
```

Push one tag at a time. Check the publish job before pushing the next one.
A signing job hands the installer to a separate Linux job. Only the publish
step uses NEARCLIP_RELEASES_TOKEN, a fine-grained token with Contents read/write
on iyk2h/nearclip-releases alone. Rotate it before expiry. Run Check release
automation on main to test access without publishing.

The Mac job verifies assets on a draft before publishing the beta. It then
commits both public README links and the signed update feed together.
Android keeps the android-preview URL. The job stages the new files, swaps
the names, verifies remote checksums and records updates/android.json.
Android versions through 0.8 check the APK asset timestamp.

If publication fails, inspect the release and the public main branch first.
Retry only failed jobs while the original artifact is retained (one day).
Never replace a published Mac build with different bytes. If a release is
already public and the artifact has expired, use a higher build number.
Interrupted Android swaps may leave stage-* files. Check the signed APK
and both checksums before removing any backup or retrying.
