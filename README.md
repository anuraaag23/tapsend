<div align="center">

<img src="assets/app_logo.png" alt="Tap Send Logo" width="112" />

# Tap Send

**Zero-Cloud Peer-to-Peer Chat, HD Voice & Video Calls, Auto-Resuming File Transfers, and Off-Grid Bluetooth Mesh**

[![Version](https://img.shields.io/badge/Version-v1.0.48-2FB87E?style=for-the-badge)](https://github.com/anuraaag23/tapsend/releases/latest)
[![Platform](https://img.shields.io/badge/Platforms-Android%20%7C%20TV%20%7C%20Win%20%7C%20Linux%20%7C%20iOS%20%7C%20macOS-3E8FB8?style=for-the-badge&logo=android&logoColor=white)](https://github.com/anuraaag23/tapsend/releases/latest)
[![Zero Cloud](https://img.shields.io/badge/Privacy-Zero%20Cloud%20%7C%20Zero%20Ads-163832?style=for-the-badge)](docs/PRIVACY_POLICY.md)
[![License](https://img.shields.io/badge/License-MIT%20%28Open%20Source%29-2FB87E?style=for-the-badge)](LICENSE)

<br />

<a href="https://github.com/anuraaag23/tapsend/releases/latest">
  <img src="https://img.shields.io/badge/Download%20Latest-Tap%20Send%20v1.0.48%20(All%20Platforms)-2FB87E?style=for-the-badge&logo=android&logoColor=white" alt="Download Tap Send v1.0.48" height="40" />
</a>

<br /><br />

<a href="https://www.buymeachai.in/ryper">
  <img src="assets/buy-me-a-chai.svg" alt="Enjoying Tap Send? Free to use and privacy-first. A chai keeps it growing. Thank you! — Buy me a chai" width="680" />
</a>

</div>

---

> **Open Source (MIT License):** Tap Send is free, open-source software licensed under the [MIT License](LICENSE). You can inspect, audit, fork, build from source, and contribute right here. Release signing keys and local build credentials are never committed to this repository.

---

## Screenshots

### Phone (Obsidian Black & Forest-Emerald Liquid Glass UI)

<table>
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshots/radar.png" alt="Live Radar Discovery Screen" width="240" /><br />
      <sub><strong>Live Radar Discovery</strong><br />Real-time Wi-Fi &amp; BLE peers, Standby wake, Rescan</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshots/chat.png" alt="Direct P2P Chat & Call Timeline" width="240" /><br />
      <sub><strong>Chat &amp; Call History</strong><br />Direct LAN messages, receipts &amp; call logs</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshots/chats-list.png" alt="Chats Overview Screen" width="240" /><br />
      <sub><strong>Quick Control Pills</strong><br />Auto-Accept, Ring Calls &amp; Hybrid BLE mode</sub>
    </td>
  </tr>
  <tr>
    <td align="center" width="33%">
      <img src="assets/screenshots/settings-appearance-mesh.png" alt="Settings Appearance & Bluetooth Mesh" width="240" /><br />
      <sub><strong>Theme, Clarity &amp; Mesh</strong><br />OS/BT name shortcut, accents &amp; Liquid Glass dock</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshots/settings-support-legal.png" alt="Support Legal & Watermark" width="240" /><br />
      <sub><strong>Telemetry &amp; Support</strong><br />Live port status, How It Works, FAQs &amp; Privacy</sub>
    </td>
    <td align="center" width="33%">
      <img src="assets/screenshots/privacy-policy-sheet.png" alt="Draggable Privacy Policy Sheet" width="240" /><br />
      <sub><strong>iOS 27-Style Info Sheets</strong><br />Drag-down grabber bar &amp; crisp close button</sub>
    </td>
  </tr>
</table>

### Tablet (Adaptive Split-Pane Landscape Layout)

<div align="center">
  <img src="assets/screenshots/tablet-landscape.png" alt="Tap Send Adaptive Tablet Landscape UI" width="820" />
  <p><em>Dual-pane tablet view running natively at 144 Hz on Xiaomi Pad 6</em></p>
</div>

---

## Why Tap Send?

- **Realtime Device Radar:** See every connected Tap Send peer (and other Wi-Fi devices, excluding the router) live — with your own phone cleanly labeled **"This Device"**.
- **30-Minute Auto-Resume File Transfers:** Direct device-to-device streaming over local Wi-Fi with zero cloud limits. If a transfer drops, retrying or re-sending the exact same file resumes right where it stopped.
- **Direct Chat & Call Logs:** Fast local messaging with delivery receipts, copy/delete controls, permanent chat wipe confirmation, and automatic logs for completed, missed, and auto-accepted calls.
- **HD Voice & Video Calling:** Low-latency local P2P audio (48 / 24 / 16 kHz AEC/NS/AGC fallback) and adaptive camera orientation handling with a free-draggable picture-in-picture preview that stays inside screen bounds.
- **Hybrid Bluetooth LE Mesh:** Keep texting nearby Tap Send users off-grid when Wi-Fi isn't available.
- **Standby Wake & Local Push Notifications:** Reach known peers even when their app is closed — with zero idle persistent notification cluttering the shade.
- **Smart Device Names (mDNS/Bonjour, Cast & Rename Icons):** Optional sharing of OS/Bluetooth names between Tap Send peers, plus real **mDNS/Bonjour (`5353`)**, **Google Cast / Android TV (`8008`)**, and **900 ms reverse DNS** friendly-name lookup for non-app Wi-Fi devices — and a **Rename Device + Icon Picker** (`Watch`, `TV`, `iPhone`, `Tablet`, `Speaker`, `Printer`, etc.) on both existing chats and Radar devices.
- **120 Hz / 144 Hz Liquid Glass UI:** Optical refraction dock, spring physics, Obsidian Black dark mode, Botanical Alabaster light mode, and customizable accents (`Emerald`, `Sapphire`, `Amber`, `Obsidian`).
- **Biometric App Lock:** Protect local conversations with a 6-digit passcode or fingerprint/Face ID.
- **Local Security & Integrity:** Streaming SHA-256 verification with **Verified** badges on completed transfers, unilateral **Trusted Device Pairing** (revocable in Settings), safe relative-path folder transfers on desktop, and strict approval gating when Auto-Accept is off.
- **Quick Share, Replies & Links:** Android system Share Sheet integration, one-tap Clipboard send/copy, copiable web links, and WhatsApp-style swipe-to-reply with tap-to-jump highlighting.
- **Battery, Speed & Privacy Hardening:** Zero idle wake/Wi-Fi locks when backgrounded on Android, per-peer chat storage, smarter BLE backoff & wake cooldowns, tuned 144 Hz Liquid Glass rendering (faster Settings/Chat transitions and zero idle toast ticks), and release builds shipped with Dart AOT obfuscation, stripped debug symbols, R8 shrinking/repackaging, and stripped verbose logs.

---

## Tap Send vs LocalSend & Other Apps

| Feature | **Tap Send** | **LocalSend** | **AirDrop** | **Quick Share** | **KDE Connect** | **SHAREit** |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **Direct Wi-Fi File Transfer** | Yes | Yes | Yes | Yes | Yes | Yes |
| **Platforms** | Android, TV, Windows, Linux, iOS, macOS | Cross-platform | Apple | Android, Win | Cross-platform | Android, iOS, Win |
| **30-Min Auto-Resume** | **Yes** | No | No | Partial | No | Partial |
| **Persistent Chat + Receipts** | **Yes** | Text only | No | No | SMS/Ping | Limited |
| **Zero-Cloud Voice & Video Calls** | **Yes** | No | No | No | No | No |
| **Off-Grid BLE Mesh Chat** | **Yes** | No | No | No | No | No |
| **Closed-App Local Wake Push** | **Yes** | No | OS-native | OS-native | Service | Service |
| **Zero Ads / Zero Tracking** | **Yes** | **Yes** | **Yes** | Google | **Yes** | **No** |
| **120/144 Hz Liquid Glass UI** | **Yes** | Material 3 | Native iOS | Material | Qt/Native | Ad-heavy |
| **Source Code** | **Open (MIT)** | Open (Apache-2.0) | Proprietary | Proprietary | Open (GPL) | Proprietary |

See the full breakdown and honest trade-offs in **[docs/COMPARISON.md](docs/COMPARISON.md)**.

---

## How It Works (Quick Summary)

1. **Connect** phones/tablets/PCs to the same Wi-Fi router/hotspot — or enable **Hybrid / BLE Mesh**.
2. **Open Radar** to discover nearby devices in real time.
3. **Tap any peer** to chat, send large files with **30-minute auto-resume**, or start a direct **voice/video call**.
4. **Stay reachable** via private local wake pulses even when Tap Send isn't open — **zero cloud servers** involved.

Read the complete architecture guide: **[docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md)**.

---

## Download & Verify (v1.0.48)

| Platform / Architecture | Release Asset | Size | SHA-256 |
| :--- | :--- | :--- | :--- |
| **Android 64-bit ARM** *(phones, tablets & TVs — recommended)* | **[TapSend-v1.0.48-android-arm64-v8a.apk](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-android-arm64-v8a.apk)** | `20.37 MB` (`21,362,717` B) | `41EC1E5F2D3555EF9C6D32FF3F045F013E0EDC81C028EAF52AD65A41C04FDAA2` |
| **Android 32-bit ARM** *(older phones & TV boxes)* | **[TapSend-v1.0.48-android-armeabi-v7a.apk](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-android-armeabi-v7a.apk)** | `17.89 MB` (`18,756,237` B) | `FE8CD79EBF76F16D445093AF95B5FA600E57DE62C179DE11C66C7A5EF88A3634` |
| **Android x86_64** *(64-bit Intel/AMD & emulators)* | **[TapSend-v1.0.48-android-x86_64.apk](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-android-x86_64.apk)** | `21.97 MB` (`23,033,883` B) | `FEF76F75C63A552DE5BA6D95FD73D9A1F88D02AB4585A0F6A59A0A0231CBF4B2` |
| **Android Universal** *(all supported ABIs combined)* | **[TapSend-v1.0.48-android.apk](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-android.apk)** | `54.73 MB` (`57,392,099` B) | `F4817B6AC24FE15861FE2DCD7B91EE8467B2DB8076829EFED57CC5D531967430` |
| **Windows 10/11 (x64 Portable)** | **[TapSend-v1.0.48-windows-x64.zip](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-windows-x64.zip)** | `12.25 MB` (`12,852,635` B) | `95FDCB01CB6FCECECB2AB16CCB00252A9AF3C432DD9386C126BFA69BBABC32A7` |
| **Linux (x64 GTK 3)** | **[TapSend-v1.0.48-linux-x64.tar.gz](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-linux-x64.tar.gz)** | `9.79 MB` (`10,271,616` B) | `D756540D8880191D7CA1A551861A80C78794C618A9468513EBE4B40B398A4FC5` |
| **iOS (iPhone / iPad — Unsigned `.ipa`)** | **[TapSend-v1.0.48-ios-unsigned.ipa](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-ios-unsigned.ipa)** | `8.21 MB` (`8,607,050` B) | `3D4CF8F17F73F2B13B7A6F4268E9E107FA0008F4905DE6B55ACF6BBB506434D8` |
| **macOS (Ad-hoc Signed `.app` in `.zip`)** | **[TapSend-v1.0.48-macos-ad-hoc.zip](https://github.com/anuraaag23/tapsend/releases/download/v1.0.48/TapSend-v1.0.48-macos-ad-hoc.zip)** | `18.96 MB` (`19,893,595` B) | `3EF33455F14F60E9FECD37627A53988EB404280FF295E8DF1CCC0BC65B0AA889` |

- **Android TV / Google TV / Fire TV setup:** All **4 Android APKs** above are now unified for phones, tablets, **and** Android TV / Google TV / Fire TV — each includes the Leanback home-screen banner (`tv_banner`), `touchscreen required=false`, and `camera.any required=false`. Pick the matching ABI (`arm64-v8a` for most newer TVs, `armeabi-v7a` for older 32-bit TV boxes, or the Universal APK if unsure) and sideload via *Send Files to TV*, USB flash drive + file manager, or `adb connect <TV_IP>:5555 && adb install <apk>`. *(For remote-only TVs without a touch/air-mouse pointer, a USB/Bluetooth mouse or remote cursor app may be helpful for fine controls.)*

- **Windows setup:** Extract the entire `TapSend-v1.0.48-windows-x64.zip` folder and run `Tap Send.exe` (keep the `.dll` files and `data/` folder alongside the `.exe`). Closing the window hides Tap Send to the system tray at ultra-low CPU/data usage while staying online on Wi-Fi (with automatic BLE Mesh fallback if Wi-Fi drops); right-click the tray icon and choose **Quit Tap Send** to exit fully.
- **Linux setup (x64):** Extract `TapSend-v1.0.48-linux-x64.tar.gz` and run `./install.sh` to install under `~/.local/share/tapsend` with a `.desktop` menu entry and `~/.local/bin/tapsend` command. *(Supports Wi-Fi LAN discovery, chat/replies/links, drag-and-drop & folder transfers with SHA-256 verification and 30-min resume, notifications while open, PIN lock, and device rename/icons. BLE Mesh, native calling, tray daemon, and biometrics are not native on Linux yet.)*
- **Android background & off-grid BLE:** By default, closing Tap Send leaves zero ongoing notification in the shade (relying on zero-notification hardware BLE wake filters). An opt-in **24/7 Off-Grid BLE Service** toggle is available under **Settings → Hybrid Transport & Bluetooth Mesh** for users who want continuous off-grid Bluetooth Mesh after closing the app.
- **Android requirements:** Android 7.0+ (API 24+), Wi-Fi or hotspot for full-speed transfers & calls, Bluetooth optional for Hybrid/BLE Mesh. *(Flutter release AOT supports `arm64-v8a`, `armeabi-v7a`, and `x86_64`; 32-bit `x86` release builds are not supported.)*
- **iOS setup (unsigned `.ipa`):** Built on GitHub Actions `macos-15`. Sideload `TapSend-v1.0.48-ios-unsigned.ipa` with **Sideloadly** (Windows/macOS), **AltStore**, or **SideStore** using your Apple ID (enable **Developer Mode** on iOS 16+, Trust your profile under *Settings → General → VPN & Device Management*, and grant **Local Network**; free Apple IDs expire every 7 days).
- **macOS setup (ad-hoc signed `.zip`):** Built on GitHub Actions `macos-15`. Extract `TapSend-v1.0.48-macos-ad-hoc.zip`, move `Tap Send.app` into `/Applications`, and on first launch run `xattr -cr "/Applications/Tap Send.app"` (or Right-click → Open) if Gatekeeper warns about ad-hoc signing.

---

## Building from Source

Prerequisites: [Flutter SDK](https://docs.flutter.dev/get-started/install) (stable channel).

```bash
git clone https://github.com/anuraaag23/tapsend.git
cd tapsend
flutter pub get

# Verify analyzer & tests
flutter analyze --no-pub
flutter test --no-pub

# Build Android APKs (unsigned unless android/key.properties is configured)
flutter build apk --release --split-per-abi --obfuscate --split-debug-info=build/debug-info/android

# Build Windows x64 / Linux x64 / macOS / iOS (on matching host OS)
flutter build windows --release
flutter build linux --release
flutter build macos --release
flutter build ios --release --no-codesign
```

> Release signing on Android reads `android/key.properties` or environment variables (`TAPSEND_KEYSTORE_PATH`, `TAPSEND_KEYSTORE_PASSWORD`, `TAPSEND_KEY_ALIAS`, `TAPSEND_KEY_PASSWORD`). Never commit keystores or property files.

---

## Documentation

- **[How It Works](docs/HOW_IT_WORKS.md)** — step-by-step guide, transport modes, ports & architecture
- **[Privacy Policy](docs/PRIVACY_POLICY.md)** — zero-cloud commitment, background tray/startup & permissions breakdown
- **[Terms & Conditions](docs/TERMS.md)** — MIT license, acceptable use & background OS limits
- **[Help Center & FAQs](docs/FAQ.md)** — troubleshooting Radar, auto-resume, BLE Mesh & APK verification
- **[App Comparison](docs/COMPARISON.md)** — Tap Send vs LocalSend, AirDrop, Quick Share, KDE Connect & SHAREit
- **[License](LICENSE)** — MIT License (Open Source)

---

## Support Tap Send

<div align="center">

<a href="https://www.buymeachai.in/ryper">
  <img src="assets/buy-me-a-chai.svg" alt="Enjoying Tap Send? Free to use and privacy-first. A chai keeps it growing. Thank you! — Buy me a chai" width="680" />
</a>

<br /><br />

**Open Source · Created & Maintained by [Anurag](https://github.com/anuraaag23)**  
[Portfolio](https://anurag-shows-portfolio.vercel.app/) · [LinkedIn](https://www.linkedin.com/in/anurag-yadav-80219a407/) · [Telegram (@Anurag_y2)](https://t.me/Anurag_y2) · [X (@Anurag_y1)](https://x.com/Anurag_y1)

<sub>&copy; 2026 Anurag · Licensed under the <a href="LICENSE">MIT License</a>.</sub>

</div>
