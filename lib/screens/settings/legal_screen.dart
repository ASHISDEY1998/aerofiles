import 'package:flutter/material.dart';
import '../../theme/apple_theme.dart';

enum LegalDocType { eula, privacyPolicy }

class LegalScreen extends StatelessWidget {
  final LegalDocType type;

  const LegalScreen({super.key, required this.type});

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isEula = type == LegalDocType.eula;

    final title = isEula ? 'License Agreement (EULA)' : 'Privacy Policy';
    final content = isEula ? _eulaText : _privacyPolicyText;

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: Text(title),
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: SelectableText(
          content,
          style: TextStyle(
            color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
            fontSize: 14,
            height: 1.6,
          ),
        ),
      ),
    );
  }

  static const String _eulaText = '''
END USER LICENSE AGREEMENT (EULA)
Last Updated: December 2026

1. Open Source License
AeroFiles is free, open-source software released under the MIT License. Its source code is published at github.com/ASHISDEY1998/aerofiles. You may use, copy, modify and share it under the terms of that license, which take precedence over anything in this agreement. This agreement explains how the app works and what you are responsible for when you use it.

2. Your Files and Content
You are solely responsible for the files you store, open, play, copy, share or delete with AeroFiles, and for having the right to do so. This includes files on servers you connect to and on other devices you pair with.

3. Servers, AeroLink and Tailscale
• AeroFiles connects to servers you add yourself (SMB, SFTP, WebDAV) with full read and write access, using the account you enter. Copying, moving, renaming and deleting on a server changes the files on that server. A server has no Recycle Bin in AeroFiles.
• AeroLink shares folders with devices you pair with a PIN. When you set a shared folder to "Others can view & change", paired devices can add, rename, move and delete files in it. Their deletions go to your Recycle Bin. Only pair with devices you trust.
• Tailscale is a separate app made by a third party. AeroFiles only asks it to connect and disconnect, and does not control or guarantee its service. Tailscale's own terms apply to it.

4. Safe Vault
Files in the Safe Vault are encrypted on your phone. If you forget your PIN and lose your recovery code, nobody can open those files, including the developer. Keep your recovery code safe and keep backups of important files.

5. Offline Copies and Sync
Offline copies are copies of server files kept on your phone. Syncing downloads new and changed files and removes the phone copies of files that were deleted on the server. A sync never changes the files on the server.

6. Updates and Beta Builds
AeroFiles tells you about new versions and downloads them from its official GitHub releases when you ask for it, and checks the file. You install it with your phone's own Files app. Beta builds are for testing and may contain bugs. Keep backups before installing them.

7. Disclaimer of Warranty
AeroFiles is provided "AS IS" and "AS AVAILABLE", with all faults and without warranty of any kind, express or implied, including fitness for a particular purpose and non-infringement, to the maximum extent permitted by law.

8. Limitation of Liability
In no event shall the developers of AeroFiles be liable for any loss of data, files or access, or for any indirect, incidental, consequential, special or exemplary damages arising out of your use of, or inability to use, the application.

9. Changes
This agreement may be updated with new versions of the app. The current version is always shown here and in the repository.
''';

  static const String _privacyPolicyText = '''
PRIVACY POLICY
Last Updated: December 2026

1. Overview
AeroFiles has no accounts, no ads, no analytics and no tracking. Your files and settings stay on your phone and on the servers and devices you choose to connect to. The developer receives nothing from the app unless you send it yourself (see Diagnostic Logs).

2. What Is Kept on Your Phone
• Saved servers: addresses, user names and passwords. Passwords are encrypted with the Android Keystore.
• AeroLink: this device's name, pairing keys and the devices you paired with.
• Favorites and Recent: files and folders you marked or opened, including their paths on your servers.
• Offline copies of server files you made available offline, and the list of what to keep in sync.
• Temporary copies of server files opened for sharing, other apps, viewing or editing. They are deleted after a day.
• Safe Vault files, encrypted, and your settings.
None of this is sent to the developer or any third party. Phone backups are turned off for AeroFiles, so it is not copied to cloud backups.

3. Network Connections the App Makes
• Your servers: only the servers you add, at the addresses you enter.
• AeroLink: while sharing or scanning is on, AeroFiles announces this device's name on your local Wi-Fi so your other devices can find it. Files move directly between your devices, encrypted.
• Updates: AeroFiles checks api.github.com for new versions, and downloads them from github.com to your Download folder when you ask for it. GitHub can see your IP address, as described in its privacy statement.
• Tailscale: away from home, AeroFiles can ask the Tailscale app on your phone to connect, and to disconnect later. Traffic to your server then goes through your Tailscale network, under Tailscale's privacy policy.
• Diagnostic Logs: only when you tap Upload Logs, the app's log is sent to dpaste.org as a link that expires after 30 days, and a GitHub issue page opens for you to report it. Passwords and access tokens are removed and IP addresses are shortened, but file and folder names may be included. Anyone with the link can read it. Diagnostic logging is off unless you turn it on.

4. Permissions and Why They Are Needed
• All files access: to browse, copy, move, rename, delete and analyze files on your storage.
• Internet, network and Wi-Fi state, Wi-Fi multicast: to reach your servers, check for updates and find AeroLink devices on your Wi-Fi.
• Foreground services, wake lock and notifications: to keep transfers, background play and AeroLink sharing running, and to show their progress.
• Battery optimization exemption (only if you allow it): so long transfers are not stopped.
• Biometrics: to unlock the app and the Safe Vault with your fingerprint or face. Your biometric data never leaves Android.

5. Third-Party Components
AeroFiles uses open-source components such as Flutter, media_kit (libmpv), dart_smb2, dartssh2 and webdav_client. None of them collect or send your personal data.

6. Changes
This policy may be updated with new versions of the app. The current version is always shown here and in the repository.

7. Contact
For questions about this policy, open an issue at github.com/ASHISDEY1998/aerofiles.
''';
}
