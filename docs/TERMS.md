# Terms & Conditions — Tap Send

**Last updated:** December 2026  
**Creator / Maintainer:** Anurag ([anuraaag23](https://github.com/anuraaag23))

By downloading, installing, building, or using **Tap Send**, you agree to these Terms & Conditions and the accompanying [MIT License](../LICENSE).

---

## 1. License & Permitted Use
- Tap Send's source code is **open source**, licensed under the **[MIT License](../LICENSE)**.
- Under the MIT License, you are free to inspect, use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the software, provided the original copyright notice and permission notice are included in all copies or substantial portions of the software.
- Official Tap Send release binaries are signed and published directly from GitHub Releases; forks and custom builds should clearly distinguish themselves from official releases to avoid user confusion.

## 2. Acceptable Use
You agree **not** to:
- Use Tap Send for unlawful, abusive, harassing, infringing, or unauthorized network scanning/access activities.
- Misrepresent unofficial or modified builds as official signed releases from `anuraaag23/tapsend`.

## 3. Peer-to-Peer Content & Network Responsibility
- Tap Send transfers messages, files, voice audio, and video streams **directly between devices** with zero cloud storage or moderation.
- You are solely responsible for the content you send, receive, and store, and for obtaining any consent required before sending files or placing voice/video calls.
- Because local-network discovery operates over Wi-Fi LAN and optional Bluetooth LE Mesh, **use Tap Send only on trusted private Wi-Fi networks or personal hotspots**. Avoid leaving discovery open on untrusted public Wi-Fi networks.

## 4. Background Operation & Operating System Limits
- **Windows:** Closing the window (`×`) hides Tap Send to the system tray at ultra-low idle CPU so it can continue receiving Wi-Fi/BLE messages and showing desktop toast notifications. Choosing **Quit Tap Send** from the tray menu (or killing the process) stops all local listeners; Windows cannot wake a completely exited desktop app from local Wi-Fi or BLE packets.
- **Start Minimized on Login (Windows, Optional):** Enabling this switch creates a per-user Windows `Run` registry entry (`--minimized`) that launches Tap Send silently to the tray when you sign in. Disabling it removes the entry.
- **24/7 Off-Grid BLE Service (Android, Optional):** Disabled by default so closing the app leaves zero ongoing notification. Enabling it keeps a foreground Bluetooth LE Mesh service active after closing, which displays a quiet ongoing Android notification and may use slightly more battery.
- **iOS (Unsigned Sideloaded `.ipa`):** Unofficial personal signing via Sideloadly/AltStore/SideStore requires periodic re-signing with a free Apple ID (typically every 7 days). iOS also suspends background listeners when the app is closed or backgrounded.
- **Linux (x64):** Desktop notifications appear while Tap Send is running; native tray daemon, BLE Mesh, native calling, and biometrics are not yet supported on Linux.
- **Incomplete Transfer Cache:** Partially received files may be cached locally on the receiving device for up to **30 minutes** to support automatic resume, after which stale cache data is cleaned up.

## 5. Updates, Availability & Changes
- Tap Send is provided on an evolving basis; features, platform support, and release artifacts may be added, modified, or discontinued at any time.
- These Terms & Conditions may be updated periodically. Continued use of an updated release constitutes acceptance of the revised terms.

## 6. Disclaimer of Warranties
TAP SEND IS PROVIDED **"AS IS"**, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, DATA INTEGRITY, OR NON-INFRINGEMENT.

## 7. Limitation of Liability
TO THE MAXIMUM EXTENT PERMITTED BY APPLICABLE LAW, THE AUTHOR SHALL NOT BE LIABLE FOR ANY INDIRECT, INCIDENTAL, SPECIAL, CONSEQUENTIAL, OR PUNITIVE DAMAGES, OR ANY LOSS OF DATA, FILES, COMMUNICATIONS, OR PROFITS, ARISING OUT OF OR RELATED TO YOUR USE OF OR INABILITY TO USE TAP SEND.

## 8. Contact
For questions, support, or issue reports, reach out via GitHub: [@anuraaag23](https://github.com/anuraaag23) or Telegram: [@Anurag_y2](https://t.me/Anurag_y2).

---

[← Back to Tap Send Home](../README.md) · [Privacy Policy](PRIVACY_POLICY.md) · [How It Works](HOW_IT_WORKS.md) · [Help Center & FAQs](FAQ.md) · [App Comparison](COMPARISON.md)
