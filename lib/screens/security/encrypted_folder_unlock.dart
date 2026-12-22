import 'package:flutter/cupertino.dart';

import '../../services/security/biometric_service.dart';
import '../../services/security/encrypted_folder_service.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import 'encrypted_folder_dialogs.dart';

/// The shared unlock flow for an encrypted folder, used by the file browser and the destination
/// picker so both open the folder the same way and both write through the encrypting layer.
///
/// Order: keys cached this session → fingerprint (if remembered) → password → recovery code.
/// Returns an open [VfsProvider] (an `EncryptedFolderVfs`), or null if cancelled or failed
/// (a toast explains failures). [inner] is the real drive; [path] is the folder on it.
Future<VfsProvider?> unlockEncryptedFolder(
  BuildContext context,
  VfsProvider inner,
  String path,
  String label, {
  bool requireFreshAuth = false,
}) async {
  final svc = EncryptedFolderService.instance;

  // Reads reuse the session key silently for convenience. Writes ask for a fresh fingerprint (or
  // password) confirmation so saving into the vault is always an explicit, authenticated action.
  if (!requireFreshAuth) {
    final cached = svc.openFromSession(inner, path, label: label);
    if (cached != null) return cached;
  } else {
    final haveKeys = svc.openFromSession(inner, path, label: label) != null || await svc.isRememberedOnDevice(inner, path);
    if (haveKeys && await BiometricService.instance.canAuthenticate()) {
      if (!context.mounted) return null;
      final ok = await BiometricService.instance.authenticate(reason: 'Confirm to save to $label');
      if (!ok) return null;
      final cached = svc.openFromSession(inner, path, label: label);
      if (cached != null) return cached;
      final dev = await svc.openFromDevice(inner, path, label: label);
      if (dev != null) return dev;
      // Not readable from device: fall through to the password prompt below.
    }
  }

  final remembered = await svc.isRememberedOnDevice(inner, path);
  final canBio = remembered && await BiometricService.instance.canAuthenticate();
  if (!context.mounted) return null;

  // Fingerprint-first: for a remembered folder, prompt the fingerprint straight away. Only if it
  // fails or is cancelled do we fall through to the password dialog (which still offers a retry).
  if (!requireFreshAuth && canBio) {
    final ok = await BiometricService.instance.authenticate(reason: 'Unlock $label');
    if (ok) {
      final vfs = await svc.openFromDevice(inner, path, label: label);
      if (vfs != null) return vfs;
    }
    if (!context.mounted) return null;
  }

  String? error;
  while (true) {
    final req = await promptUnlock(context, folderName: label, biometricAvailable: canBio, error: error);
    if (req == null || !context.mounted) return null;
    switch (req.action) {
      case UnlockAction.biometric:
        {
          final ok = await BiometricService.instance.authenticate(reason: 'Unlock $label');
          if (ok) {
            final vfs = await svc.openFromDevice(inner, path, label: label);
            if (vfs != null) return vfs;
            error = 'Could not read the saved key — enter the password.';
          } else {
            error = 'Fingerprint not recognised.';
          }
          break;
        }
      case UnlockAction.recovery:
        {
          if (!context.mounted) return null;
          final code = await promptRecoveryCode(context);
          if (code != null) {
            final r = await svc.unlockWithRecovery(inner, path, code, label: label);
            if (r.outcome == UnlockOutcome.opened) {
              if (context.mounted) await offerRememberEncrypted(context, inner, path);
              return r.vfs;
            }
            error = 'That recovery code did not work.';
          } else {
            error = null;
          }
          break;
        }
      case UnlockAction.password:
        {
          final r = await svc.unlockWithPassword(inner, path, req.password!, label: label);
          if (r.outcome == UnlockOutcome.opened) {
            if (context.mounted) await offerRememberEncrypted(context, inner, path);
            return r.vfs;
          }
          if (r.outcome == UnlockOutcome.notEncrypted) {
            if (context.mounted) AeroToast.show(context, message: 'This folder is not encrypted.', tone: AeroToastTone.warning);
            return null;
          }
          error = 'Wrong password. Try again.';
          break;
        }
    }
    if (!context.mounted) return null;
  }
}

/// After a first successful unlock, offers to remember the key behind the fingerprint.
Future<void> offerRememberEncrypted(BuildContext context, VfsProvider inner, String path) async {
  final svc = EncryptedFolderService.instance;
  if (await svc.isRememberedOnDevice(inner, path)) return;
  if (!await BiometricService.instance.canAuthenticate()) return;
  if (!context.mounted) return;
  final yes = await showCupertinoDialog<bool>(
    context: context,
    builder: (ctx) => AeroDialog(
      title: const Text('Unlock with Fingerprint?'),
      content: const Text(
        'Remember this folder’s key on this phone so you can open it with your fingerprint next time. '
        'The key is protected by the phone’s secure hardware.',
        style: TextStyle(fontSize: 13),
      ),
      actions: [
        AeroDialogAction(child: const Text('Not Now'), onPressed: () => Navigator.pop(ctx, false)),
        AeroDialogAction(child: const Text('Remember'), isDefaultAction: true, onPressed: () => Navigator.pop(ctx, true)),
      ],
    ),
  );
  if (yes == true) {
    final ok = await svc.rememberOnDevice(inner, path);
    if (!ok && context.mounted) {
      AeroToast.show(context, message: 'This phone cannot store the key securely.', tone: AeroToastTone.warning);
    }
  }
}
