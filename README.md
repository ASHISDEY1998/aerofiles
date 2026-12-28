<p align="center">
  <img src="playstore_assets/feature_graphic_1024x500.png" alt="AeroFiles Banner" width="100%" />
</p>

<h1 align="center">AeroFiles</h1>
<p align="center">
  <b>A modern, high-performance file manager and local network media player for Android.</b><br>
  <i>Designed with clean OLED dark aesthetics, hardware AES-256 Safe Vault, native SMB/SFTP network streaming, built-in universal video playback, and Recycle Bin data protection.</i>
</p>

<p align="center">
  <a href="https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles-arm64-v8a.apk">
    <img src="https://img.shields.io/badge/Direct_Download-AeroFiles_v3.0.4_(arm64_39MB)-0A84FF?style=for-the-badge&logo=android&logoColor=white" alt="Download APK" />
  </a>
</p>

<p align="center">
  <a href="https://github.com/ASHISDEY1998/aerofiles/releases"><img src="https://img.shields.io/github/v/release/ASHISDEY1998/aerofiles?color=0A84FF&label=Release&style=flat-square" alt="Release" /></a>
  <img src="https://img.shields.io/badge/Platform-Android_8.0+-3DDC84?style=flat-square&logo=android&logoColor=white" alt="Android 8.0+" />
  <img src="https://img.shields.io/badge/Architecture-ARM64_%7C_ARMv7_%7C_x86__64-blue?style=flat-square" alt="Arch" />
  <img src="https://img.shields.io/badge/Engine-Flutter_%7C_libmpv-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter" />
  <img src="https://img.shields.io/badge/Security-AES--256_Vault-green?style=flat-square" alt="Security" />
  <img src="https://img.shields.io/badge/Mesh-AeroLink_Private_P2P-cyan?style=flat-square" alt="AeroLink Mesh" />
  <img src="https://img.shields.io/badge/Theme-OLED_Dark_%26_Light-000000?style=flat-square" alt="Theme" />
  <img src="https://img.shields.io/badge/License-MIT-orange?style=flat-square" alt="License" />
</p>

---

## 📲 Direct Downloads (v3.0.4 / Build 136)

Download the official release for your device:

| Package | Architecture / Target | Download Link | Size | Description |
| :--- | :--- | :---: | :---: | :--- |
| **AeroFiles (arm64)** | **64-bit ARM (`arm64-v8a`)** | [📥 **Download**](https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles-arm64-v8a.apk) | **~39 MB** | **Recommended** for almost all modern phones and tablets |
| **AeroFiles (armv7)** | 32-bit ARM (`armeabi-v7a`) | [📥 **Download**](https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles-armv7.apk) | **~37 MB** | Older Android devices |
| **AeroFiles (x86_64)** | 64-bit Intel/AMD (`x86_64`) | [📥 **Download**](https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles-x86_64.apk) | **~44 MB** | Chromebooks & Android emulators |
| **AeroFiles (Universal)**| All Architectures | [📥 **Download**](https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles.apk) | **~116 MB** | One APK with every native library |
| **AeroFiles App Bundle** | Android App Bundle (`.aab`) | [📥 **Download**](https://github.com/ASHISDEY1998/aerofiles/releases/latest/download/AeroFiles.aab) | **~90 MB** | Signed bundle for app stores |

* **Android Compatibility:** Android 8.0 (Oreo) to Android 15+
* **Play Protect:** AeroFiles is installed from GitHub, not Google Play, so Android may show a Play Protect warning. Choose **More details → Install anyway**. Every release is signed with the same key.
* **Updating:** tap **Download** in AeroFiles; it downloads and installs the update in the app. Android asks you to confirm.

---

## 📸 Screenshots

<p align="center">
  <img src="playstore_assets/screenshots/1_home_storage.png" width="30%" alt="Local Files" />
  &nbsp;&nbsp;
  <img src="playstore_assets/screenshots/2_media_library.png" width="30%" alt="Media Library" />
  &nbsp;&nbsp;
  <img src="playstore_assets/screenshots/5_network_smb.png" width="30%" alt="Network, AeroLink and Servers" />
</p>

<p align="center">
  <img src="playstore_assets/screenshots/6_settings_theme.png" width="30%" alt="Settings" />
  &nbsp;&nbsp;
  <img src="playstore_assets/screenshots/7_settings_player_network.png" width="30%" alt="Video Player and Network Settings" />
  &nbsp;&nbsp;
  <img src="playstore_assets/screenshots/8_settings_security.png" width="30%" alt="Security and Safe Vault Settings" />
</p>

<p align="center">
  <img src="playstore_assets/screenshots/4_storage_analyzer.png" width="30%" alt="Storage Analyzer" />
  &nbsp;&nbsp;
  <img src="playstore_assets/screenshots/9_settings_about.png" width="30%" alt="Vault, Diagnostics and About" />
</p>

---

## 🆕 What's New in v3.0.4

* **Crash fixed:** the app no longer closes, again and again, while a downloaded video is turned into an MP4. A file that crashes Android's decoder twice is skipped.
* **Web browser:** more videos from embedded players can be found and downloaded.
* **Logs:** an option keeps a copy of the diagnostic log in the Download folder.

## 🆕 What's New in v3.0.3

* **Your files:** moving between two saved entries of the same server no longer deletes the file, and replacing a file keeps the old one until the new copy is complete.
* **Web browser:** pages opened in new tabs are unloaded to save memory, pop-ups can be allowed per site, and ads stay blocked while the app is busy.
* **Sizes:** written the same way on every screen.

## 🆕 What's New in v3.0.2

* **Stability:** fixes a blank screen after swiping back on tablets, a crashing web page closing the app, and freezes after a page loaded.
* **Web browser:** back returns to the previous page, sign-in and payment windows work, more ads and pop-ups are blocked, and email and phone links open their app.
* **Downloads:** files a page creates itself can be saved, stream sound carries on after a dropped connection, and you're asked before an unfinished download is deleted.
* **Tablet:** the sidebar collapses to icons.

## 🆕 What's New in v3.0.1

* **Web browser (optional):** turn it on under **Settings → Web Browser** to get a Browser tab with tabs, bookmarks, private tabs, ad blocking and downloads that pause and resume, to your phone or your server. YouTube and protected video cannot be saved.
* **Fixes:** image previews in the duplicate finder, including HEIC, and several safety fixes for encrypted folders, offline copies and updates.

## 🆕 What's New in v3.0.0

* **Refreshed, modern interface:** files animate in as folders load, lists pull down to refresh, and loading shows a skeleton placeholder instead of a bare spinner — all with built-in motion, so the app size is unchanged. Everything honours the system **Reduce Motion** setting.
* **Swipe gestures:** swipe a file row right to **Share**, left to **Delete**.
* **Vibration & Sound controls:** new **Feedback** settings let you turn haptics and the soft tap sound on or off, app-wide.
* **Reorganised Settings:** a dedicated **Software Updates** section near the top, Background Transfers grouped under Network, and tidier section names.
* **Fixes:** the video player's zoom indicator no longer gets stuck on screen.

## 🆕 What's New in v2.16.0

* **Encrypted Remote Folder:** turn any folder on a network drive (SMB/SFTP/WebDAV/USB on a server) into an encrypted folder. Files are encrypted on your phone *before* they're uploaded, so the server only ever stores scrambled file names and contents — anyone opening the drive elsewhere sees nothing readable.
* **Per-folder password + recovery code**, like the Safe Vault. Unlock with your **fingerprint** (password is the fallback), set a **decoy password** that opens an empty view, and the folder **re-locks when you leave** it.
* **Encrypt files already on the drive** in place — no reformatting needed.
* **Verify copies:** optional size check after a transfer confirms the server copy arrived complete.

## 🆕 What's New in v2.15.0

* **Storage Cleaner:** large files, old downloads, APK files, WhatsApp media and empty folders on one screen, next to cache and temp files. You choose what goes.
* **Lists stay up to date:** the Library and open folders show restored, deleted, renamed and new files right away, also files from other apps when you return.
* **Safer updates:** AeroFiles downloads and checks updates itself, and your phone's Files app installs them. AeroFiles no longer has the permission to install other apps.

## 🆕 What's New in v2.14.0

* **Full access to your server:** copy and move between server folders and between servers. Share, Open with, the PDF and text viewer, Video Info, Trim, Merge and Edit Photo all work on server files.
* **Offline copies that stay in sync:** make a server folder or file available offline, and AeroFiles keeps it up to date: new and changed files are downloaded, deleted ones removed. Sync by hand or automatically.
* **AeroLink view & change:** each shared folder can be view-only or open for changes by paired devices. Discovery is more reliable, also with Tailscale running.
* **Recent & Favorites for server files**, with Tailscale routing when you're away.
* **Video player:** Background Play, A–B repeat and frame step.
* **Photo tools:** rotate, crop, resize, convert (HEIC to JPG) and remove location before sharing.
* **Folder Size view**, **Hide from Gallery** and a **Decoy PIN** for the Safe Vault.
* **Reliability:** server actions reconnect after the phone sleeps, and the sort order is remembered.

---

## 🌟 Features

### 🎬 1. Universal Video & Audio Player
* **Plays almost anything:** MKV, MP4, AVI, MOV, WebM, TS, M2TS, VOB, 3GP and more, with hardware decoding for HEVC (10-bit HDR), AV1, VP9 and H.264 up to 4K.
* **Watching:** auto landscape for landscape videos, Picture-in-Picture when you leave the app, a mini player when you press Back, autoplay of the next video, and resume from where you stopped.
* **Background Play:** keep a video's sound going with the screen off.
* **Practice tools:** A–B repeat and frame-by-frame stepping.
* **Subtitles & audio tracks:** embedded and external subtitles (SRT, ASS, SSA) and switching between audio tracks.
* **Gestures:** brightness and volume swipes, double-tap to seek, pinch to zoom and aspect-ratio modes.
* **Audio player:** MP3, FLAC, AAC, WAV, OGG and M4A, with headset controls.
* **Video Info:** length, resolution, frame rate, formats and bitrate, also for videos on a server.

### 🌐 2. Home Servers (SMB, SFTP & WebDAV)
* **Connect to** Windows shares, Samba, ZimaOS, TrueNAS, Unraid, Synology, QNAP, Nextcloud and other WebDAV servers.
* **Full read and write access:** copy, move, rename and delete on the server, between folders and between servers. Moves on one server happen on the server itself.
* **Stream without downloading:** play large videos straight from the server, with seeking.
* **Automatic Tailscale:** at home AeroFiles uses your home address. Away, it switches Tailscale on, connects, and switches it off again after a time you choose. No Always-on VPN is needed.
* **Trusted connections:** SFTP servers and WebDAV certificates are confirmed once and remembered.
* **Offline copies with sync:** keep server folders on the phone for trips. AeroFiles downloads new and changed files and removes ones deleted on the server. It never removes copies when the server can't be read.

### ⚡ 3. AeroLink (Private Device-to-Device Sharing)
* **Share folders between your phones and tablets** on the same Wi-Fi, with no server needed.
* **Paired with a 6-digit PIN**, then encrypted. Other devices and browsers on the network can't get in.
* **View-only or view & change** for each shared folder. Files that paired devices delete go to the sharing phone's Recycle Bin.
* **Stream and copy** videos, music and files directly between devices.

### 🛡️ 4. Safe Vault
* **AES-256 encryption** of the files you choose, with a key protected by your PIN (Argon2id). New files carry a tamper check.
* **Hidden from Google Photos and gallery apps**, and only shown in the app when turned on in Settings.
* **6-digit PIN with fingerprint unlock**, a **recovery code** for after a reinstall, and a **Decoy PIN** that opens a separate, empty vault.
* **One-tap restore** to the original folder.

### 📁 5. Everyday File Tools
* **Media Library** grouped by folder, with list and grid views.
* **Recent & Favorites** for files and folders on the phone and on servers.
* **Batch rename**, **ZIP creation** (with an optional password) and unpacking of ZIP, TAR and more.
* **Storage cleaner:** large files, old downloads, APK files, WhatsApp media, empty folders, and cache and temp files on one screen. Nothing of yours is selected for you.
* **Duplicate finder** that compares content, with previews before removing.
* **Built-in PDF and text viewer**, **photo tools** and **video trim & merge**.
* **Folder Size** chart, **Hide from Gallery**, and a **Recycle Bin** with Undo.
* **Home screen widgets:** storage, shortcuts and one-tap servers.
* **Background transfers** with progress, pause on network loss and automatic resume.

### 📱 6. Tablets & Foldables
* **Side-by-side folders** and a sidebar layout on large screens, plus keyboard shortcuts.

---

## 🛠️ Tech Stack & Architecture

| Layer | Technologies |
| :--- | :--- |
| **Framework** | [Flutter](https://flutter.dev) (Dart 3) |
| **Media Player Engine** | [`media_kit`](https://pub.dev/packages/media_kit) + native [`libmpv`](https://mpv.io) |
| **Network Protocols** | [`dart_smb2`](https://pub.dev/packages/dart_smb2) (SMB 2/3), [`dartssh2`](https://pub.dev/packages/dartssh2) (SFTP), WebDAV & HTTP |
| **Cryptography** | [`pointycastle`](https://pub.dev/packages/pointycastle) (AES-256 CTR), [`crypto`](https://pub.dev/packages/crypto) (SHA-256, MD5) |
| **Biometrics & Security** | [`local_auth`](https://pub.dev/packages/local_auth) (`FlutterFragmentActivity`) |
| **Native Android Layer** | Kotlin with Android storage APIs, `AudioManager`, `ThumbnailUtils`, `MediaMetadataRetriever` |
| **UI Design System** | Custom Cupertino-inspired OLED Dark Mode & Clean Light Mode (`AppleTheme`) |

---

## 🏗️ Build from Source

### Prerequisites
* Flutter SDK (3.24.0 or higher)
* Android SDK (API 34 / 37) & NDK (28.2+)
* Java 17

### Instructions
```bash
# 1. Clone repository
git clone https://github.com/ASHISDEY1998/aerofiles.git
cd aerofiles

# 2. Fetch Flutter packages
flutter pub get

# 3. Run Static Code Analysis & Unit Tests
flutter analyze --no-fatal-infos
flutter test

# 4. Build Split per-ABI Release APKs (~34 MB each)
flutter build apk --split-per-abi

# 5. Build Google Play App Bundle (.aab)
./gradlew :app:bundleRelease
```

---

## 🤝 Contributing

Contributions, issues, and feature requests are welcome! Please check the [Contributing Guidelines](CONTRIBUTING.md) before submitting a Pull Request.

---

## 📄 Privacy & License

* **Privacy First:** AeroFiles has no accounts, ads, analytics or tracking. It only connects to the servers and devices you add, to GitHub for updates, and to a paste site when you choose to upload a diagnostic log. See the [Privacy Policy](playstore_assets/PRIVACY_POLICY.md).
* **License:** Licensed under the [MIT License](LICENSE).
