# Privacy Policy — Tap Send

**Last updated:** December 2026  
**Owner / Developer:** Anurag ([anuraaag23](https://github.com/anuraaag23))

Tap Send is built around a simple commitment: **your messages, files, voice calls, and video calls belong strictly on your own devices.**

---

## 1. Zero Cloud Servers & Zero Tracking
- Tap Send operates exclusively **peer-to-peer** over your local Wi-Fi network and optional Bluetooth LE Mesh.
- **No user accounts**, phone numbers, or email addresses are required.
- **No cloud servers** store, relay, or inspect your messages, files, or call media.
- **No advertising SDKs**, analytics trackers, or behavioral telemetry are included.

## 2. Direct Peer-to-Peer Transfers
- Messages, files, voice audio, and video streams travel directly between the sending and receiving devices on your local network or Bluetooth range.
- Incomplete incoming files are cached locally on the **receiving device only** for up to **30 minutes** to allow automatic resume if a transfer is interrupted, after which stale cache data is cleaned up automatically.
- Completed files are saved directly to your device storage (e.g., `Downloads/Tap Send` on Android). Tap Send never uploads copies to external storage.

## 3. Device Identity & Local Discovery
- Your chosen display name — and optionally your device's OS/Bluetooth model name for Tap Send peers — is shared **only with nearby devices** on your local Wi-Fi subnet or Bluetooth range so peers can identify who is connecting.
- On the Radar screen, Tap Send may query standard local-network UPnP/SSDP device labels strictly from private local (RFC1918) addresses to display friendly names of nearby Wi-Fi devices. No queries are sent to public internet hosts.

## 4. Camera, Microphone & Permissions
Tap Send requests permissions solely for local peer-to-peer features:

| Permission | Purpose |
| :--- | :--- |
| **Camera** | Used strictly during active video calls you place or accept. Never recorded or uploaded. |
| **Microphone** | Used strictly during active voice/video calls you place or accept. Never recorded or uploaded. |
| **Bluetooth / Nearby Devices** | Used for optional Hybrid / BLE Mesh discovery, off-grid text chat, and standby wake signals. |
| **Location (Android)** | Required by Android OS APIs on certain versions to discover nearby Wi-Fi / Bluetooth devices. Your GPS coordinates are never collected, stored, or transmitted. |
| **Storage / Photos / Files** | Used to let you pick files to send and to save received files locally. |
| **Notifications** | Used to alert you of incoming messages, files, and calls (including when the app is closed). |
| **Biometrics / App Lock** | Optional device-side authentication (fingerprint / Face ID / PIN) to lock Tap Send locally. Handled entirely by your operating system. |

## 5. Local Network Security Note
Because Tap Send runs directly over your local Wi-Fi or hotspot without central servers, **use it on trusted private Wi-Fi networks or personal hotspots**. Avoid leaving discovery open on untrusted public Wi-Fi networks.

## 6. Full User Control & Deletion
- You can clear individual conversations or **permanently delete entire chats** directly inside the app.
- Deleting a received file from your device's Files or Gallery removes it completely; Tap Send does not keep hidden cloud backups.
- You can switch Transport Mode (`Hybrid`, `Wi-Fi`, or `BLE Mesh`) or disable App Lock at any time in **Settings**.

## 7. Children's Privacy
Tap Send does not collect personal information from anyone, including children, because it operates without accounts or external data collection servers.

## 8. Contact
For privacy questions or bug reports, reach out via GitHub: [@anuraaag23](https://github.com/anuraaag23) or Telegram: [@Anurag_y2](https://t.me/Anurag_y2).

---

[← Back to Tap Send Home](../README.md) · [How It Works](HOW_IT_WORKS.md) · [Help Center & FAQs](FAQ.md) · [App Comparison](COMPARISON.md)
