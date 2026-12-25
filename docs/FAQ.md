# Help Center & FAQs

### Why is a nearby phone missing from the Radar list?
- Confirm both devices are connected to the **same Wi-Fi network** or mobile hotspot.
- Check that **AP Isolation / Client Isolation** is turned off in your router settings (some guest Wi-Fi networks block device-to-device discovery).
- For **BLE Mesh** discovery, ensure Bluetooth and the required Nearby Devices / Location permissions are granted on both phones.
- Tap **Rescan** on the Radar tab to trigger an immediate sweep.

### How does interrupted file auto-resume work?
Incoming file slices are stored locally in a temporary **30-minute resume cache**. If Wi-Fi flickers or a transfer stops mid-way, either tap **Retry** on the transfer bubble or pick and send that **exact same file again** — Tap Send continues right from the saved byte offset.

### What happens if I delete a received file from storage?
Tap Send links directly to the saved file on your device instead of keeping hidden duplicates or cloud copies. If you delete it from your Files app or Gallery, tapping the chat bubble detects the missing file and alerts **"File Not Found"**.

### Can messages and calls reach me when my app is closed?
Yes. Known Tap Send peers on the same Wi-Fi (or within Bluetooth wake range) receive lightweight local wake pulses so push notifications and incoming call alerts appear even when the app is closed — without leaving an idle persistent notification sitting in your notification bar.

### How does Bluetooth Mesh messaging work without Wi-Fi?
Turn **Bluetooth ON** on both devices and set **Transport Mode** in Settings to **Hybrid** or **BLE Mesh**. Devices discover each other via BLE GATT and exchange text messages and delivery receipts directly without needing a Wi-Fi router or internet. *(Note: Large files and HD video calls require Wi-Fi.)*

### Why does Android show "Install unknown apps" or Play Protect warning?
Because Tap Send's release APK is distributed directly from GitHub Releases instead of the Google Play Store. Always verify you downloaded it from `github.com/anuraaag23/tapsend/releases` and check the published **SHA-256 checksum** before installing.

### Is Tap Send free? Are there ads or subscriptions?
Tap Send is **free to use**, with **no ads, no accounts, and no subscriptions**. If it saves you time, you can optionally support ongoing development via [Buy me a chai](https://www.buymeachai.in/ryper).

### How do I install Tap Send on iPhone / iPad (iOS `.ipa`)?
GitHub Actions builds an **unsigned** `.ipa` because publishing signed iOS apps requires a paid Apple Developer account.
1. Download the `.ipa` from GitHub Releases and verify its **SHA-256 checksum**.
2. Sideload it with **Sideloadly** (Windows/macOS), **AltStore**, or **SideStore** using your Apple ID for personal signing *(free Apple IDs expire every 7 days and need re-signing; paid certs or TrollStore avoid that)*.
3. On iOS 16+, enable **Settings → Privacy & Security → Developer Mode** if prompted.
4. Go to **Settings → General → VPN & Device Management**, tap your Apple ID, and tap **Trust**.
5. Launch Tap Send and allow **Local Network**, **Bluetooth**, and **Notifications**.

### How do I install Tap Send on Linux (x64)?
Extract `TapSend-v1.0.48-linux-x64.tar.gz` and run `./install.sh` — it installs under `~/.local/share/tapsend` with a desktop menu entry and `~/.local/bin/tapsend`. *(BLE Mesh, native calling, tray daemon, and biometrics are not native on Linux yet.)*

### Is Tap Send open source?
Yes! Tap Send is **open-source software** licensed under the **[MIT License](../LICENSE)**. You can browse, audit, fork, build, and contribute directly in this repository. Official compiled releases are published on GitHub Releases with SHA-256 checksums.

### How do I report a bug or request a feature?
Open an issue on the [Tap Send GitHub repository](https://github.com/anuraaag23/tapsend/issues) or reach out via [Telegram (@Anurag_y2)](https://t.me/Anurag_y2) or [X (@Anurag_y1)](https://x.com/Anurag_y1).

---

[← Back to Tap Send Home](../README.md) · [How It Works](HOW_IT_WORKS.md) · [Privacy Policy](PRIVACY_POLICY.md) · [App Comparison](COMPARISON.md)
