<img src="assets/mooncub.png" width="104" align="right" alt="">

# Mooncub

Always-on-top, frameless macOS viewer for Philips Avent Baby Monitor+ cameras (such as the SCD971 and SCD973), built around [AventProxy](https://github.com/thekoma/aventproxy).

## Install

```bash
brew install --cask v3rm0n/tap/mooncub
```

Upgrading from Nursery View? Run `brew update` and `brew upgrade --cask v3rm0n/tap/mooncub`. Homebrew recognizes the previous cask name. Mooncub keeps the original preferences and Keychain service. macOS may ask you to approve access to your saved sign-in.

## Checking the picture

The clock shows when a different picture last reached the video bridge on your Mac. **Delay** measures the time from the bridge to the viewer, including buffering and decoding. Once a second, the HUD shows the average delay of new frames received during that second. Delays below half a second appear as **Delay <0.5s**.

If pictures stop changing, the reading shows the age of the last picture. The reading turns red as soon as the current delay reaches **two seconds**, even between updates. If timing is unavailable, the delay shows a dash and the clock uses the time the viewer received the picture.

The camera stream lacks a reliable capture time. The picture may already be delayed when it reaches the Mac, even if the displayed delay is small. Moving the window, zooming and refreshing the temperature leave the frame time unchanged.

- If video stops or the same picture repeats for **two seconds**, a red warning replaces the picture. Check on your baby directly if you're unsure.
- A different picture restores the view. After **eight seconds** without a change, Mooncub reconnects automatically. The warning stays up if the same picture returns.
- A separate Mac helper covers the viewer with a warning if the app stops responding for about two seconds. It receives only window coordinates and dimensions. **Hang alert off** means this helper is unavailable. After a long pause or Mac sleep, the viewer discards queued video and reconnects.

An unchanging scene can trigger a warning. A delayed stream, a loop or small changes introduced by the camera can still look current. A Mac or display freeze can also prevent warnings. Use the viewer as an aid to supervision.

## Switching networks

When reconnecting, Mooncub tries the camera service’s cloud relay when available. If HD fails on both routes, it tries standard definition (SD) on both, then repeats. The delay between attempts increases from one second to a maximum of 30 seconds. **Reconnect** starts a fresh HD attempt immediately.

The viewer shows the current connection step, video quality, elapsed time and the previous error. If your session has expired, right-click to sign out and sign in again.

The camera must stay online. If you turn off Wi-Fi on your Mac, it needs another internet connection, such as Ethernet or USB tethering.

## Controls

Once signed in with your Philips Avent Baby Monitor+ account, the window switches to a frameless, edge-to-edge floating video view:

- **Zoom (`100%` – `800%`)**:
  - Trackpad pinch-to-zoom (anchored at cursor)
  - Mouse scroll wheel or `⌘` + scroll
  - Double-click to toggle `200%` / `100%`
  - `+` / `-` / `0` (or `⌘+` / `⌘-` / `⌘0`)
  - Right-click → **Set Zoom Level**
- **Resize window** — Drag any edge or corner. The video fills the window without stretching. When the shapes differ, the sides or the top and bottom are cropped. The viewer remembers your window size.
- **Show Full Video** — Right-click the video and choose **Show Full Video** to reset zoom, center the picture and fit the window to the camera's aspect ratio.
- **Pan** — Use two-finger scrolling or the arrow keys to see cropped edges, even at `100%`. When zoomed in, you can also click and drag.
- **HUD** — Right-click the video and open **HUD**, or use **View → HUD**. Toggle **Time**, **Delay**, **Stream route** and **Temperature** independently. The top-left route badge shows **Relay** when either end uses TURN, **Local** for a direct connection to a private or link-local address, and **Direct** for other unrelayed connections. Mooncub remembers your choices. Freeze and app-hang warnings stay active even with all readings hidden.
- **Temperature** — Right-click the video or open **View → Temperature** to change units or choose a corner. The camera reading refreshes every 30 seconds. A dash means no reading is available.
- **Camera Audio** — Plays through your Mac’s default sound output. Toggle **Camera Audio** from the right-click menu or **View → Camera Audio**. Audio starts enabled and Mooncub remembers your choice. Adjust the volume with your Mac’s sound controls.
- **Move window**: Click-and-drag at `100%` zoom, or `⌘` + drag / `⌥` + drag at any zoom level.
- **Menu**: Right-click anywhere on the video (or use the macOS menu bar) for **Reconnect**, **Always on Top**, **Camera**, **Sign Out…**, and **Quit**.

## Build from source

Requires macOS (Apple Silicon), Xcode Command Line Tools with Swift and [uv](https://docs.astral.sh/uv/).

```bash
./build.sh
```

The packaged app is created at `dist/Mooncub.app` with bundle ID `ee.enum.mooncub`. The default build uses an ad hoc signature for local testing.

## Publish a macOS release

On the release Mac, use the Enum OU Developer ID Application certificate with its private key and a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow). Set the new version in `build.sh` and build from the commit you intend to release.

```bash
SIGNING_IDENTITY="Developer ID Application: Enum OU (RPKB885ZHH)" ./build.sh
QT_QPA_PLATFORM=offscreen PYTHONPATH=.build/client .build/venv/bin/python -m unittest discover -s tests
./package-release.sh --keychain-profile Mooncub
```

The packaging script submits the signed app to Apple, staples the ticket and checks Gatekeeper before creating the final ZIP and checksum. It also accepts the `notarytool` API key options in place of a Keychain profile.

If the connection drops after upload, keep the same app intact and resume with `NOTARY_SUBMISSION_ID="your-submission-id" ./package-release.sh --keychain-profile Mooncub`.

After all checks pass, push the commit and publish the verified files from the same checkout.

```bash
version=$(plutil -extract CFBundleShortVersionString raw dist/Mooncub.app/Contents/Info.plist)
gh release create "v$version" --target "$(git rev-parse HEAD)" --title "Mooncub $version" --generate-notes \
  dist/Mooncub-macOS-arm64.zip dist/SHA256SUMS.txt
```

GitHub Actions verifies the published download. Update the [Homebrew cask](https://github.com/v3rm0n/homebrew-tap/blob/main/Casks/mooncub.rb) with the version and the SHA-256 from the final ZIP.

## Credits & Licenses

- Licensed under the [MIT License](LICENSE).
- Uses [AventProxy](https://github.com/thekoma/aventproxy) (MIT) and `avent-webrtc-bridge` (MIT).
