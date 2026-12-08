# DroidBridge

**iPhone Mirroring–style screen mirroring and control for Android phones, from a macOS app.**

DroidBridge pairs a macOS app with an Android phone over Wi-Fi, mirrors the phone's screen into a floating
window, and sends keyboard/mouse input over Bluetooth Classic HID. It uses **no AccessibilityService and no
runtime ADB** — the phone side is a normal app with normal permissions.

- **Version:** 2.0.0 · **Package / Bundle ID:** `com.jayanth.droidbridge`
- **Branch:** `product/v2` (clean rewrite; the earlier PoCs are archived on `archive/poc-v1`)
- **Status:** all six phases implemented and verified against a physical device (OnePlus Nord, Android 12 /
  API 31) on macOS. Some items remain open — see [Known limitations](#known-limitations).

---

## What works

| Area | State | Notes |
|---|---|---|
| **macOS app (SwiftUI, Liquid Glass)** | ✅ Working | Empty state, pairing sheet, multi-phone hub with settings panel, floating mirror window, menu bar extra, `DroidBridge v2.0.0` footer |
| **Android app (Compose, Material 3 Expressive / You)** | ✅ Working | Onboarding with real permission prompts, pairing screen, connected dashboard, `DroidBridge v2.0.0` footer |
| **Discovery** | ✅ Working | Bonjour/mDNS `_droidbridge._tcp` |
| **Pairing & session** | ✅ Working | TLS 1.3 mutual auth, 6-digit Short Authentication Code, trust store in macOS Keychain / Android Keystore (AES-GCM), automatic reconnect after relaunch, no code prompt on reconnect |
| **Screen mirroring** | ✅ Working | Android `MediaProjection` + `MediaCodec` H.264 → macOS VideoToolbox; foreground service with a Stop notification; portrait ⇄ landscape auto-resize; `FLAG_SECURE` screens render black |
| **Bluetooth Classic HID** | ✅ Working | Combined keyboard + relative mouse + consumer reports over L2CAP `0x0011` / `0x0013`; system-wide typing, clicks, scroll, `Cmd` → `Ctrl`, right-click → Back; routed to the focused mirror window |
| **Clipboard sync** | ✅ Working | Bidirectional UTF-8 text over the pinned TLS session, echo suppression, auto-sync polling on the Mac, **Sync Clipboard Now** fallback on Android |
| **File transfer** | ✅ Working | Drag a file onto the mirror window (or Send File… in the hub / menu bar); Android reassembles into `Downloads/` via MediaStore, chunked at 64 KiB over TLS |
| **Keep phone awake** | ✅ Working | `SCREEN_BRIGHT_WAKE_LOCK` + `ACQUIRE_CAUSES_WAKEUP`, mirrored by `FLAG_KEEP_SCREEN_ON` |
| **Screen off while mirroring** | ✅ Working | Optional `screen_off` control drives the phone panel to brightness 0 and restores it on stop (needs **Modify system settings**) |
| **Multi-phone** | ⚠️ Partially verified | The Mac accepts 2+ concurrent TLS sessions and the UI renders both; only one physical handset was available (B-006) |
| **Audio** | ❌ Not implemented | Optional Phase 3 scope; the toggle and `RECORD_AUDIO` permission exist but no capture/playback (B-007) |

Everything above except audio is wired end to end and was exercised on real hardware. Verification evidence
for each phase lives in [Docs/BACKLOG.md](Docs/BACKLOG.md).

---

## How it works

| Channel | Technology | Used for |
|---|---|---|
| Discovery | Bonjour / mDNS (`_droidbridge._tcp`) | Finding the Mac on the LAN |
| Control, video, clipboard, files | TCP + TLS 1.3 (mutual auth, pinned) | Everything that isn't input |
| Keyboard & mouse | Bluetooth Classic HIDP (SDP + L2CAP `0x0011`/`0x0013`) | Input to the phone, no Accessibility or ADB |

Frames over the TLS channel are length-prefixed: `[4-byte length][1-byte type][payload]`, with types for
hello/pair, video, audio, clipboard, control, ping/pong and file. The full protocol and permissions matrix is
in [Docs/ARCHITECTURE_AND_PROTOCOL.md](Docs/ARCHITECTURE_AND_PROTOCOL.md).

---

## Repository layout

```
android/                 Android app (Kotlin, Jetpack Compose, minSdk 31)
  app/src/main/java/com/jayanth/droidbridge/
    network/             Discovery, TLS bridge link, wire protocol, trust store, file receiver
    mirror/              MediaProjection service, encoder, launcher
    ui/                  Material 3 Expressive screens, theme, components
macos/                   macOS app (Swift 6, SwiftUI, macOS 26+)
  project.yml            XcodeGen spec — the project file is generated, edit this instead
  DroidBridge/
    Network/             LAN server, TLS, wire protocol, peer trust store
    Bluetooth/           Classic HID SDP/L2CAP service (Objective-C shim) + input router
    Video/               VideoToolbox H.264 decoding
    Views/               Root, pairing, hub, mirror window, menu bar, theme
Docs/                    Product spec, engineering guide, architecture, backlog
```

---

## Building and running

Both apps are built locally; there is no store distribution and no Apple Developer account requirement
beyond a local signing identity.

### Android

Requirements: JDK 17, Android SDK with API 37 (`compileSdk 37`, `minSdk 31`).

```bash
cd android
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

`adb` is used here only to install the APK and to read `logcat`/`dumpsys` while developing. The app itself
never uses ADB.

### macOS

Requirements: macOS 26+, Xcode 27, [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```bash
cd macos
xcodegen generate
xcodebuild -project DroidBridge.xcodeproj -scheme DroidBridge -configuration Debug build
```

Or open `macos/DroidBridge.xcodeproj` in Xcode and run the `DroidBridge` scheme.

The app must be **signed with a real local identity** (`CODE_SIGN_IDENTITY: "Apple Development"` in
`macos/project.yml`). An ad-hoc signature changes its code requirement on every rebuild, so macOS forgets the
Bluetooth grant and re-prompts each launch (B-019).

---

## First run

1. Install the Android app and open it. Tap **Allow permissions** to grant nearby-devices and notification
   access, then **Continue**.
2. Launch DroidBridge on the Mac and press **+ Connect a Phone**.
3. Both sides show the same 6-digit code — confirm it on both to complete the pinned TLS pairing.
4. Bond the Mac once in **System Settings → Bluetooth** (the pairing sheet links straight there). After that,
   the HID link reconnects on its own.
5. On the Mac hub, choose **Start Mirroring**; accept the Android screen-capture prompt. The floating mirror
   window opens and the Mac's keyboard and mouse now control the phone.

Connection is automatic afterwards: relaunching either app reconnects from the pinned trust store.

---

## Known limitations

These are deliberate trade-offs or platform limits, tracked in [Docs/BACKLOG.md](Docs/BACKLOG.md):

- **Audio** is not implemented (B-007); mirroring is video only.
- **Recents** maps to `Alt+Tab` (app switching), not the card overview — Android exposes no HID usage for
  Overview, and the compliant alternatives (Accessibility/ADB input) are forbidden (B-011).
- **Bluetooth class of device** cannot be overridden on this host, so the Mac shows as a laptop in Android's
  Bluetooth list even though HID works (B-010).
- **macOS HID channel availability:** after a `bluetoothd` restart, only the first freshly launched app gets
  incoming L2CAP channels; the workaround is `sudo killall bluetoothd`, relaunch, then reconnect from the phone
  (B-012).
- **Second handset** for full multi-phone coverage is still needed (B-006).
- **Packet-loss injection** on a real Wi-Fi link was not exercised (B-008).
- **Final debugging-off acceptance sweep** is deferred (B-014); every functional check passed with ADB used
  only for installs, launches, logs and `dumpsys`.
- **Background clipboard** (Android 10+) can only be read while the app is foreground; use the
  **Sync Clipboard Now** button when mirroring with the Android app backgrounded.
- **`FLAG_SECURE`** screens (banking, DRM) render black in the stream by Android design.
- **MediaProjection consent** must be repeated after a stop on Android 14+, since the capture token is
  single-use.

---

## Docs

- [Docs/PRODUCT_SPEC.md](Docs/PRODUCT_SPEC.md) — product requirements and macOS/Android UX flows
- [Docs/AI_DEVELOPMENT_GUIDE.md](Docs/AI_DEVELOPMENT_GUIDE.md) — engineering rules and the Phase 1–6 roadmap
- [Docs/ARCHITECTURE_AND_PROTOCOL.md](Docs/ARCHITECTURE_AND_PROTOCOL.md) — transports, wire protocol, permissions
- [Docs/BACKLOG.md](Docs/BACKLOG.md) — open items and the per-phase verification notes
- [AGENTS.md](AGENTS.md) — non-negotiable constraints for contributors

## Scope

Personal use only: no App Store or Play Store publishing, no Apple Developer account. Please keep the
"no AccessibilityService, no runtime ADB" rule intact — it is the reason this works without hacks.
