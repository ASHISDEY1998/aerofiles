import 'package:flutter/cupertino.dart';

import '../../services/offline_service.dart';
import '../../widgets/aero_toast.dart';

/// Syncs the offline copies now, turning Tailscale on if needed, and says what changed.
Future<OfflineSyncResult?> syncOfflineCopies(BuildContext context) async {
  if (OfflineService.syncing.value) return null;
  AeroToast.show(context, message: 'Syncing offline copies…', tone: AeroToastTone.info);
  final result = await OfflineService.syncAll();
  if (context.mounted) {
    AeroToast.show(
      context,
      message: OfflineService.describe(result),
      tone: result.unreachable.isNotEmpty || result.unreadable > 0 ? AeroToastTone.warning : AeroToastTone.success,
      duration: const Duration(seconds: 4),
    );
  }
  return result;
}
