# How Tap Send Works

Tap Send is a **zero-cloud, peer-to-peer communication app** built for fast local sharing, direct chat, and HD voice/video calls across devices near you — without accounts, servers, ads, or an active internet connection.

---

## Step-by-Step Overview

### 1. Connect Wi-Fi or Turn On Bluetooth Mesh
- Join the same local Wi-Fi router or mobile hotspot for full-speed LAN file transfers, chat, and HD calling.
- Switch **Transport Mode** to **Hybrid** (default) or **BLE Mesh** to keep chatting with nearby Tap Send devices over Bluetooth Low Energy even when Wi-Fi is unavailable.

### 2. Discover Devices Live on the Radar Tab
- Opening the **Radar** tab starts real-time local discovery and shows:
  - **Tap Send Peers** (other devices with Tap Send installed — labeled as live or Standby when their app is closed).
  - **Other Wi-Fi Devices** connected to the same local network (excluding the router itself).
  - **This Device** in its own labeled row so your own device never clutters the radar ring.
- Tap Send peers can automatically share their OS/Bluetooth device name (optional one-tap **Use** shortcut in Settings) so friends appear with clear, recognizable names instead of raw IP addresses.
- Standard UPnP/SSDP local network metadata may enrich names of compatible non-app devices on the LAN using strict private-network checks.

### 3. Direct P2P File Transfers with 30-Minute Auto-Resume
- Files stream **directly device-to-device** over your local Wi-Fi socket — no cloud upload, no compression, and no artificial file-size caps.
- Incoming incomplete file slices are cached locally on the receiver for up to **30 minutes**.
- If a transfer pauses or disconnects mid-way:
  - Tap **Retry** on the message bubble, **or**
  - Pick and send that exact same file again.
  - Tap Send resumes cleanly from the saved byte offset instead of starting from zero.
- After a transfer finishes, Tap Send links straight to the saved file on your device (`Downloads/Tap Send` on Android). If you later delete that file from Files or Gallery, tapping it alerts **"File Not Found"**.

### 4. Local Chat, HD Voice & HD Video Calls
- **Direct Chat:** Real-time text messaging with delivery receipts, unread indicators, message copy, and permanent chat deletion confirmation.
- **Voice & Video Calls:** Direct P2P calling on your local network with hardware-tuned audio (48 kHz / 24 kHz / 16 kHz AEC/NS/AGC fallback) and adaptive camera orientation handling so front/rear cameras render upright across phones and tablets.
- **Free-Draggable Picture-in-Picture:** During video calls, the preview window can be dragged smoothly anywhere inside screen bounds without drifting off-screen.
- **Smart Auto-Logs:** Completed, missed, and auto-accepted calls are recorded cleanly inside the conversation timeline.

### 5. Private Standby Wake & Local Push Notifications
- When a known Tap Send peer on the same Wi-Fi (or nearby Bluetooth wake range) closes the app, Tap Send avoids cluttering the shade with an idle persistent notification.
- Sending a message or placing a call triggers a lightweight local wake signal so the receiving device displays a real push notification (and rings for up to 45 seconds on incoming calls, stopping immediately if the caller hangs up).

---

## High-Level Network Architecture

```text
  Phone A (Tap Send)                           Phone B / Tablet / PC (Tap Send)
 ┌─────────────────────┐                       ┌───────────────────────────────┐
 │  Radar / Chat /     │  UDP Discovery (45455)│  Radar / Chat /               │
 │  Files / Calls      │◄─────────────────────►│  Files / Calls                │
 │                     │                       │                               │
 │  Direct Transfer    │  HTTP Stream (45456)  │  30-Min Resume Cache +        │
 │  & Message Engine   │◄─────────────────────►│  Local Storage / Downloads    │
 │                     │                       │                               │
 │  HD Audio / Video   │   Direct LAN UDP/P2P  │  Adaptive Camera & AEC Audio  │
 │  Hybrid BLE Mesh    │◄─────────────────────►│  Off-Grid Text & Receipts     │
 └─────────────────────┘     BLE GATT Mesh     └───────────────────────────────┘
                         Zero Cloud Servers
```

| Layer | Role | Ports / Channel |
| :--- | :--- | :--- |
| **Discovery Beacon** | Real-time presence & device identity on local Wi-Fi | UDP `45455` |
| **Direct Transfer & Chat** | Local messages, file streams, byte-offset resume, call signaling | HTTP `45456` (local LAN) |
| **Voice & Video Media** | Low-latency direct audio and camera streams | Direct local LAN sockets |
| **Off-Grid Backup** | Text chat & delivery receipts without Wi-Fi | Bluetooth Low Energy (GATT) |
| **Standby Wake** | Wakes known nearby peers for notifications/calls when app is closed | Local Wi-Fi + BLE wake pulse |

---

## Supported Transport Modes

| Mode | Best For | Capabilities |
| :--- | :--- | :--- |
| **Hybrid (Recommended)** | Everyday use | High-speed Wi-Fi LAN for everything + automatic BLE Mesh fallback for chat when Wi-Fi drops |
| **Wi-Fi Only** | Maximum battery savings on known routers | Local discovery, fast file transfer, chat, voice & video calling |
| **BLE Mesh** | Off-grid / no router or hotspot | Peer discovery, text messaging, and delivery receipts over Bluetooth LE |

---

## Refresh Rate & Performance

- Designed for **120 Hz / 144 Hz** displays using hardware-accelerated rendering, dynamic display mode selection (`preferredDisplayModeId` on Android), and 120 FPS spring physics.
- Release Android binaries are hardened with **Dart AOT obfuscation**, **R8 shrinking/repackaging**, stripped debug symbols, and stripped verbose logs.
- Note: Actual frame rate can vary by device OS power policies and thermal limits.

---

[← Back to Tap Send Home](../README.md) · [Privacy Policy](PRIVACY_POLICY.md) · [Help Center & FAQs](FAQ.md) · [App Comparison](COMPARISON.md)
