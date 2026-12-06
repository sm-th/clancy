# Clancy

Clancy collects searchable text from your active window on macOS 15 or newer (Apple Silicon). It uses Apple Vision and a local SQLite archive. Screenshots stay in memory; no audio, input events, telemetry, or network services are used.

## Try a build

Download `Clancy-macOS-arm64.dmg` from [GitHub Releases](https://github.com/sm-th/clancy/releases/latest). Open the disk image and drag `Clancy.app` onto the Applications shortcut. The app is ad-hoc signed, not notarized. If macOS blocks a build you trust, use **System Settings > Privacy & Security > Open Anyway**. Do not disable Gatekeeper globally.

From the menu bar, grant **Screen Recording** and **Accessibility**, then select **Enable Collection**. Enable **Launch at Login** if you want collection to continue after logging in again. Pause persists. Capture stops while locked or asleep and resumes only when collection is still enabled. Apps on the exclusion list are skipped; an unidentified window is never replaced by a display capture. Use **Excluded Apps** to add apps with sensitive content. Clancy does not identify passwords displayed inside other apps.

**History** opens recent observations with word search (use double quotes for an exact phrase), selectable text, and deletion. The underlying file is `~/Library/Application Support/Clancy/history.sqlite3`. Confirmed observations are kept until deleted; the database file may keep allocated space for future entries. To copy the archive manually, quit Clancy first or use the SQLite backup API: copying only the main file while WAL is active can omit committed entries. Nothing is uploaded.

## Check the overhead

Open **Diagnostics** for a recent sample of Clancy's own CPU use (100% is one core), resident memory, OCR rate and latency, and on-disk archive size including WAL and SHM. Battery percentage and Low Power Mode refer to the whole Mac, not the energy attributable to Clancy. The menu shows a brief CPU and OCR-rate summary.

Compare collection enabled versus paused, on battery, with the same foreground app and brightness. Keep Diagnostics closed while collecting the comparison; check both Clancy and WindowServer in Activity Monitor. Static reading should cause far fewer OCR attempts than scrolling, an extended scroll should capture intermediate and final text, and switching to an excluded app or locking the Mac should stop capture. Verify that History still works after relaunch. CI runs scheduling and archive tests; actual capture and energy observations need a logged-in Mac with permissions.

## Publish a release

Set the short version in `Resources/Info.plist`, increment `CFBundleVersion`, then push a matching `v` tag (for example, `v0.1.1`). GitHub Actions runs the tests, checks the mounted disk image, and publishes the DMG and its SHA-256 checksum.
