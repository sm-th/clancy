# Clancy

Clancy collects searchable text from the frontmost ordinary window of your active app on macOS 15 or newer (Apple Silicon). It uses Apple Vision and a local SQLite archive, with optional compressed window images. No audio, input events, telemetry, or network services are used.

## Try a build

Download `Clancy-macOS-arm64.dmg` from [GitHub Releases](https://github.com/sm-th/clancy/releases/latest). Open the disk image and drag `Clancy.app` onto the Applications shortcut. The app is ad-hoc signed, not notarized. If macOS blocks a build you trust, use **System Settings > Privacy & Security > Open Anyway**. Do not disable Gatekeeper globally.

From the menu bar, grant **Screen Recording**, then select **Enable Collection**. Accessibility access is not needed. In **Diagnostics**, enable **Launch at Login** if you want collection to continue after logging in again. Pause persists. Capture stops while locked or asleep and resumes only when collection is still enabled.

The standalone 1Password app and other built-in password manager exclusions are always blocked before capture. Use **Excluded Apps** to add other apps. Clancy does not capture the whole display or include child windows. It cannot tell whether a permitted window contains a secret: pause collection or exclude the browser before displaying secrets in a page or browser extension. This applies to OCR even when image saving is off.

### If capture stops after an update

Check **Diagnostics > Permissions for This Copy**. An ad-hoc build has a new code identity even when the bundle ID stays the same, so macOS can show an enabled entry for an older build. Quit Clancy, remove its entry in **System Settings > Privacy & Security > Screen & System Audio Recording**, then add and enable `/Applications/Clancy.app` and relaunch it. This does not touch the history database. If the stale entry cannot be removed in Settings, quit Clancy and run the scoped command below, then grant access to the current app again.

```sh
tccutil reset ScreenCapture ai.andysmith.clancy
```

Reauthorization can be needed again for future ad-hoc updates. Keeping grants across updates requires releases signed with a consistent code-signing identity, such as Developer ID.

## History

**History** opens recent observations with word search (use double quotes for an exact phrase), selectable text, saved window images, and deletion. The underlying file is `~/Library/Application Support/Clancy/history.sqlite3`. To copy the archive manually, quit Clancy first or use the SQLite backup API: copying only the main file while WAL is active can omit committed entries. Nothing is uploaded.

Each observation also keeps where every recognized line sat in the window, so text from a sidebar, a status bar or a second pane can be told apart from the main content. History draws the lines at their positions above the plain text; faint lines had low OCR confidence. In the archive this is the `layout` column of `readings`, JSON of the form `{"w": 1512, "h": 945, "lines": [{"x": 8, "y": 40, "w": 70, "h": 14, "c": 99, "t": "Spaces"}]}`: the window size and each line's box in window points from the top-left corner, Vision's confidence from 0 to 100, and the text. Observations recorded before version 0.1.12 have no layout.

By default, Clancy saves only recognized text and window metadata. Enable **Save Window Images** in **Diagnostics** to also keep a JPEG preview of each sampled change sent to OCR, even if no text is found. New previews are at most 768 pixels on the long edge and 48 KiB each; OCR still uses the original capture. Clancy keeps the latest 1,000 previews; text-only entries do not use those slots. Older observations with text remain searchable, and image-only entries expire with their images. Existing images are not recompressed when upgrading. The byte limit applies to new JPEGs, not to the full database or journal. Turning the setting off stops saving new images without erasing existing ones. A saved image can show anything visible in the window, including a password or token.

## Optional ActivityWatch watcher

Clancy does not require ActivityWatch or connect to it. To import Clancy OCR text into ActivityWatch without updating Clancy, see the separate [aw-watcher-clancy](https://github.com/sm-th/aw-watcher-clancy) project.

## Check the overhead

Open **Diagnostics** for the capture status, a recent sample of Clancy's own CPU use (100% is one core), resident memory, OCR rate and latency, and on-disk archive size including WAL and SHM. Battery percentage and Low Power Mode refer to the whole Mac, not the energy attributable to Clancy. The menu does not refresh these metrics while you use it.

Clancy uses public macOS APIs to select the frontmost ordinary visible window owned by the active app. It matches the Window Server ID, process ID, and bundle ID before capture, never the title. If the top window or active app changes during capture, it skips the frame. The frontmost ordinary window is not always the window that has keyboard focus.

In **Diagnostics > Settings**, set **Wait after switching windows** and **Screenshot interval** separately. Both default to one second. The first setting gives a new foreground window time before its first screenshot. The second limits how often Clancy takes screenshots, even while the window is scrolling or updating. An unchanged image is not sent to OCR again.

The menu bar shows a viewfinder when collection is enabled, a pause symbol when paused, and a warning triangle when capture is blocked. Open the menu for the reason. Missing Screen Recording access and an unavailable archive show a warning as soon as Clancy detects them. Other capture failures that last at least five seconds also show a warning; **Diagnostics** records the last sustained failure. A menu bar app in front, such as Control Center while one of its panels is open, has no ordinary window: Clancy waits without a warning and resumes when an app with a window is active again. A matching error goes to the local macOS unified log (subsystem `ai.andysmith.clancy`, category `Capture`). The warning includes the app's bundle ID when available and a reason, not titles, recognized text, or images.

Compare collection enabled versus paused, on battery, with the same foreground app and brightness. Keep Diagnostics closed while collecting the comparison; check both Clancy and WindowServer in Activity Monitor. Static reading should cause far fewer OCR attempts than scrolling; a changing window should be sampled no more often than the screenshot interval. Switching to an excluded app or locking the Mac should stop capture. Verify that History still works after relaunch. CI runs scheduling and archive tests; actual capture and energy observations need a logged-in Mac with permissions.

## Publish a release

Releases are automatic. Write commit subjects as [Conventional Commits](https://www.conventionalcommits.org): `fix:` raises the patch version, `feat:` the minor version, and `feat!:` or a `BREAKING CHANGE:` footer the major version; types such as `ci:`, `docs:`, `test:` or `chore:` do not release. After the tests pass on a push to `main`, semantic-release picks the next version from the commits since the last `v` tag, packages the disk image with that version, tags `vX.Y.Z`, and publishes the GitHub release with notes, the Clancy DMG, and its SHA-256 checksum. The version is not stored in the repository: `scripts/package.sh` writes `CFBundleShortVersionString` from the release, or from the latest tag for other builds, and `CFBundleVersion` as the commit count of the packaged revision.
