import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Material, MaterialType;

import '../../services/security/encrypted_folder_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';

/// Lists the encrypted folders this phone knows about, and lets the user forget a remembered key or
/// drop a folder from the list. The folders themselves (and their files) stay on their drives — this
/// only manages what this phone remembers.
class EncryptedFoldersScreen extends StatefulWidget {
  const EncryptedFoldersScreen({super.key});

  @override
  State<EncryptedFoldersScreen> createState() => _EncryptedFoldersScreenState();
}

class _EncryptedFoldersScreenState extends State<EncryptedFoldersScreen> {
  List<KnownEncryptedFolder> _folders = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    final folders = await EncryptedFolderService.instance.knownFolders();
    if (mounted) {
      setState(() {
        _folders = folders;
        _loading = false;
      });
    }
  }

  Future<void> _forgetKey(KnownEncryptedFolder f) async {
    await EncryptedFolderService.instance.forgetOnDevice(f.id);
    if (mounted) {
      AeroToast.show(context, message: 'Fingerprint unlock turned off for this folder', tone: AeroToastTone.success);
    }
    await _reload();
  }

  Future<void> _remove(KnownEncryptedFolder f) async {
    final yes = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: const Text('Remove From List?'),
        content: const Text(
          'This only forgets the folder on this phone, including any saved fingerprint key. The folder '
          'and its files stay encrypted on their drive and can be opened again with the password.',
          style: TextStyle(fontSize: 13),
        ),
        actions: [
          AeroDialogAction(child: const Text('Cancel'), onPressed: () => Navigator.pop(ctx, false)),
          AeroDialogAction(child: const Text('Remove'), isDestructiveAction: true, onPressed: () => Navigator.pop(ctx, true)),
        ],
      ),
    );
    if (yes == true) {
      await EncryptedFolderService.instance.removeFromIndex(f.id);
      await _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = MediaQuery.of(context).platformBrightness == Brightness.dark;
    final text = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final sub = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    return CupertinoPageScaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      navigationBar: CupertinoNavigationBar(
        middle: const Text('Encrypted Folders'),
        backgroundColor: isDark ? AppleColors.darkCard : AppleColors.lightCard,
      ),
      child: Material(
        type: MaterialType.transparency,
        child: SafeArea(
        child: _loading
            ? const Center(child: CupertinoActivityIndicator())
            : _folders.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 36),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.lock_shield, size: 56, color: sub),
                          const SizedBox(height: 14),
                          Text(
                            'No encrypted folders yet.\nOpen a folder on a drive and tap the shield to encrypt it.',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 14, color: sub),
                          ),
                        ],
                      ),
                    ),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.all(16),
                    itemCount: _folders.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 10),
                    itemBuilder: (_, i) {
                      final f = _folders[i];
                      return Container(
                        decoration: BoxDecoration(
                          color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        padding: const EdgeInsets.fromLTRB(16, 14, 8, 14),
                        child: Row(
                          children: [
                            Icon(CupertinoIcons.lock_shield_fill, color: AppleColors.systemBlue),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(f.label, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: text)),
                                  const SizedBox(height: 2),
                                  Text(
                                    f.rememberedOnDevice ? 'Fingerprint unlock on' : 'Password each time',
                                    style: TextStyle(fontSize: 12, color: sub),
                                  ),
                                ],
                              ),
                            ),
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 8),
                              onPressed: () => _showActions(f),
                              child: Icon(CupertinoIcons.ellipsis, color: sub),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
        ),
      ),
    );
  }

  void _showActions(KnownEncryptedFolder f) {
    showCupertinoModalPopup<void>(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: Text(f.label),
        closeLabel: 'Cancel',
        actions: [
          if (f.rememberedOnDevice)
            AeroSheetAction(
              icon: CupertinoIcons.hand_raised,
              label: 'Turn off fingerprint unlock',
              onPressed: () {
                Navigator.pop(ctx);
                _forgetKey(f);
              },
            ),
          AeroSheetAction(
            icon: CupertinoIcons.delete,
            label: 'Remove from this phone',
            isDestructiveAction: true,
            onPressed: () {
              Navigator.pop(ctx);
              _remove(f);
            },
          ),
        ],
      ),
    );
  }
}
