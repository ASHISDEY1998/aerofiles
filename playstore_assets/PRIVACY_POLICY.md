# Privacy Policy for AeroFiles

**Last updated:** December 2026

AeroFiles has no accounts, no ads, no analytics and no tracking. Your files and settings stay on your phone and on the servers and devices you choose to connect to. The developer receives nothing from the app unless you send it yourself (see *Diagnostic logs*).

### 1. What is kept on your phone
* **Saved servers:** addresses, user names and passwords. Passwords are encrypted with the Android Keystore.
* **AeroLink:** this device's name, pairing keys and the devices you paired with.
* **Favorites and Recent:** files and folders you marked or opened, including their paths on your servers.
* **Offline copies** of server files you made available offline, and the list of what to keep in sync.
* **Temporary copies** of server files opened for sharing, other apps, viewing or editing. They are deleted after a day.
* **Safe Vault** files (encrypted) and your settings.

None of this is sent to the developer or any third party. Android backups are turned off for AeroFiles, so it is not copied to cloud backups.

### 2. Network connections the app makes
* **Your servers:** only the servers you add, at the addresses you enter.
* **AeroLink:** while sharing or scanning is on, AeroFiles announces this device's name on your local Wi-Fi so your other devices can find it. Files move directly between your devices, encrypted.
* **Updates:** AeroFiles checks `api.github.com` for new versions and downloads updates from `github.com`. GitHub can see your IP address, as described in its privacy statement.
* **Web browser** (off until you turn it on): pages you open and files you download come from those websites, which see your visit as with any browser. Searches go to the search engine you choose. History, bookmarks and open tabs stay on your phone.
* **Tailscale:** away from home, AeroFiles can ask the Tailscale app on your phone to connect, and to disconnect later. Traffic to your server then goes through your Tailscale network, under Tailscale's privacy policy.
* **Diagnostic logs:** only when you tap *Upload Logs*, the app's log is sent to `dpaste.org` as a link that expires after 30 days, and a GitHub issue page opens for you to report it. Passwords and access tokens are removed and IP addresses are shortened, but file and folder names may be included. Anyone with the link can read it. Diagnostic logging is off unless you turn it on.

### 3. Permissions and why they are needed
* **All files access (`MANAGE_EXTERNAL_STORAGE`):** to browse, copy, move, rename, delete and analyze files on your storage.
* **Internet, network and Wi-Fi state, Wi-Fi multicast:** to reach your servers, check for updates and find AeroLink devices on your Wi-Fi.
* **Foreground services, wake lock and notifications:** to keep transfers, background play and AeroLink sharing running, and to show their progress.
* **Battery optimization exemption** (only if you allow it): so long transfers are not stopped.
* **Install packages:** to install AeroFiles updates you downloaded.
* **Biometrics:** to unlock the app and the Safe Vault with your fingerprint or face. Your biometric data never leaves Android.

### 4. Third-party components
AeroFiles uses open-source components such as Flutter, media_kit (libmpv), dart_smb2, dartssh2 and webdav_client. None of them collect or send your personal data. AeroFiles contains no advertising or analytics SDKs.

### 5. Changes to this policy
This policy may be updated with new versions of the app. The current version is always shown in the app and in this repository.

### 6. Contact
If you have questions or suggestions about this policy, please contact:
* Email: `ashisdey128@gmail.com`
* GitHub: [https://github.com/ASHISDEY1998/aerofiles](https://github.com/ASHISDEY1998/aerofiles)
