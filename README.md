# Clancy

Clancy collects searchable text from your active window on macOS 15 or newer (Apple Silicon). It uses Apple Vision and a local SQLite archive, with optional compressed window images. No audio, input events, telemetry, or network services are used.

## Try a build

Download `Clancy-macOS-arm64.dmg` from [GitHub Releases](https://github.com/sm-th/clancy/releases/latest). Open the disk image and drag `Clancy.app` onto the Applications shortcut. The app is ad-hoc signed, not notarized. If macOS blocks a build you trust, use **System Settings > Privacy & Security > Open Anyway**. Do not disable Gatekeeper globally.

From the menu bar, grant **Screen Recording** and **Accessibility**, then select **Enable Collection**. In **Diagnostics**, enable **Launch at Login** if you want collection to continue after logging in again. Pause persists. Capture stops while locked or asleep and resumes only when collection is still enabled. Apps on the exclusion list are skipped; an unidentified window is never replaced by a display capture. Use **Excluded Apps** to add apps with sensitive content. Clancy does not identify passwords displayed inside other apps.

### If capture stops after an update

Check **Diagnostics > Permissions for This Copy**. An ad-hoc build has a new code identity even when the bundle ID stays the same, so macOS can show an enabled entry for an older build. Quit Clancy, remove its entry for the affected permission in **System Settings > Privacy & Security > Screen & System Audio Recording** or **Accessibility**, then add and enable `/Applications/Clancy.app` and relaunch it. This does not touch the history database. If the stale entry cannot be removed in Settings, quit Clancy and run the corresponding scoped command below, then grant access to the current app again.

```sh
tccutil reset ScreenCapture ai.andysmith.clancy
tccutil reset Accessibility ai.andysmith.clancy
```

Reauthorization can be needed again for future ad-hoc updates. Keeping grants across updates requires releases signed with a consistent code-signing identity, such as Developer ID.

## History

**History** opens recent observations with word search (use double quotes for an exact phrase), selectable text, saved window images, and deletion. The underlying file is `~/Library/Application Support/Clancy/history.sqlite3`. To copy the archive manually, quit Clancy first or use the SQLite backup API: copying only the main file while WAL is active can omit committed entries. Nothing is uploaded.

By default, Clancy saves only recognized text and window metadata. Enable **Save Window Images** in **Diagnostics** to also keep a JPEG preview of each sampled change sent to OCR, even if no text is found. New previews are at most 768 pixels on the long edge and 48 KiB each; OCR still uses the original capture. Clancy keeps the latest 1,000 previews; text-only entries do not use those slots. Older observations with text remain searchable, and image-only entries expire with their images. Existing images are not recompressed when upgrading. The byte limit applies to new JPEGs, not to the full database or journal. Turning the setting off stops saving new images without erasing existing ones. A saved image can show anything visible in the window, including a password or token.

## Optional ActivityWatch watcher

Clancy does not require ActivityWatch or connect to it. To import Clancy OCR text into ActivityWatch without updating Clancy, see the separate [aw-watcher-clancy](https://github.com/sm-th/aw-watcher-clancy) project.

## Check the overhead

Open **Diagnostics** for the capture status, a recent sample of Clancy's own CPU use (100% is one core), resident memory, OCR rate and latency, and on-disk archive size including WAL and SHM. Battery percentage and Low Power Mode refer to the whole Mac, not the energy attributable to Clancy. The menu does not refresh these metrics while you use it.

Clancy resolves the focused window to its exact Window Server ID through a private macOS API, then captures just that window. It does not guess from titles or bounds. If the ID is unavailable or the window changes during capture, it skips the frame.

A capture failure that lasts at least five seconds shows a warning icon in the menu bar and records the last warning in **Diagnostics**. A matching error goes to the local macOS unified log (subsystem `ai.andysmith.clancy`, category `Capture`). The warning includes the app's bundle ID when available and a reason, not titles, recognized text, or images.

Compare collection enabled versus paused, on battery, with the same foreground app and brightness. Keep Diagnostics closed while collecting the comparison; check both Clancy and WindowServer in Activity Monitor. Static reading should cause far fewer OCR attempts than scrolling, an extended scroll should capture intermediate and final text, and switching to an excluded app or locking the Mac should stop capture. Verify that History still works after relaunch. CI runs scheduling and archive tests; actual capture and energy observations need a logged-in Mac with permissions.

## Publish a release

Set the short version in `Resources/Info.plist`, increment `CFBundleVersion`, then push a matching `v` tag. GitHub Actions runs the tests, checks the mounted disk image, and publishes the Clancy DMG and its SHA-256 checksum.
