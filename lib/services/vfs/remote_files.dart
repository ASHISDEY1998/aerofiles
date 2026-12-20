import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show LinearProgressIndicator;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/network_connection.dart';
import '../../models/vfs_node.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';
import '../log_service.dart';
import '../network/aerolink_service.dart';
import '../network/server_route.dart';
import '../settings_service.dart';
import 'aerolink_vfs.dart';
import 'sftp_vfs.dart';
import 'smb_vfs.dart';
import 'vfs_provider.dart';
import 'webdav_vfs.dart';

/// Gets files from servers and AeroLink devices onto this phone for things that need a real
/// file: sharing, other apps, the PDF and text viewers, trimming. Copies go to a temporary
/// folder that is cleared after a day.
class RemoteFiles {
  static final RemoteFiles instance = RemoteFiles._();
  RemoteFiles._();

  /// Network drives that are open, by the id their files carry in `remoteStorageId`.
  final Map<String, WeakReference<VfsProvider>> _open = {};

  /// Called by each network drive when it is created.
  void register(VfsProvider vfs) => _open[vfs.providerId] = WeakReference(vfs);

  /// How long a downloaded copy is kept.
  static const keepFor = Duration(days: 1);

  /// The drive a file came from: one that is open, else a new connection from the saved
  /// server or paired AeroLink device. Away from home it goes through Tailscale like the
  /// Network tab. Null if the server is gone or cannot be reached. Without [turnOnTailscale]
  /// only a server that answers now (at home, or with Tailscale already on) is used.
  Future<VfsProvider?> vfsFor(
    String? providerId, {
    void Function(String status)? onStatus,
    bool turnOnTailscale = true,
  }) async {
    if (providerId == null || providerId.isEmpty) return null;
    final open = _open[providerId]?.target;
    if (open != null) return open;

    if (providerId.startsWith('aerolink_')) {
      final id = providerId.substring('aerolink_'.length);
      for (final d in AeroLinkService.instance.nearbyDevices.value) {
        if (d.deviceId == id && d.isPaired) return AeroLinkVfs(device: d, authToken: d.authToken!);
      }
      return null;
    }

    NetworkConnection? conn;
    for (final c in SettingsService.instance.savedConnections) {
      if (c.id == providerId) conn = c;
    }
    if (conn == null) return null;
    if (!turnOnTailscale) {
      if (await ServerRoute.answers(conn.host, conn.port)) {
        // At home
      } else if (conn.hasRemote && await ServerRoute.answers(conn.viaRemote.host, conn.viaRemote.port)) {
        conn = conn.viaRemote;
      } else {
        return null;
      }
    } else if (conn.hasRemote) {
      final route = await ServerRoute.reach(conn, onStatus: onStatus);
      conn = route.connection;
      if (conn == null) return null;
    }
    return switch (conn.protocol) {
      ProtocolType.smb => SmbVfs(conn),
      ProtocolType.sftp => SftpVfs(conn),
      ProtocolType.webdav => WebDavVfs(conn),
      _ => null,
    };
  }

  /// Where the copy of [node] goes. The same file, unchanged, maps to the same place, so a
  /// second open does not download it again.
  @visibleForTesting
  static String cachePathFor(String cacheRoot, VfsNode node) {
    final key = sha1
        .convert(utf8.encode('${node.remoteStorageId}|${node.path}|${node.size}|${node.modified.millisecondsSinceEpoch}'))
        .toString()
        .substring(0, 16);
    final name = node.name.replaceAll(RegExp(r'[/\\]'), '_');
    return p.join(cacheRoot, key, name);
  }

  Future<String> _cacheRoot() async {
    Directory base;
    try {
      base = await getTemporaryDirectory();
    } catch (_) {
      base = Directory.systemTemp; // No app folders (tests)
    }
    return p.join(base.path, 'remote_open');
  }

  /// Removes copies older than [keepFor].
  Future<void> _prune(String root) async {
    try {
      final dir = Directory(root);
      if (!await dir.exists()) return;
      final cutoff = DateTime.now().subtract(keepFor);
      await for (final e in dir.list()) {
        if (e is Directory && (await e.stat()).modified.isBefore(cutoff)) {
          await e.delete(recursive: true).catchError((_) => e);
        }
      }
    } catch (_) {}
  }

  /// Copies [nodes] to this phone, with a progress popup that can be canceled. Files on this
  /// phone are returned as they are. Null if it was canceled or failed (the user is told why).
  Future<List<File>?> fetch(
    BuildContext context,
    List<VfsNode> nodes, {
    VfsProvider? vfs,
    bool onTop = false,
  }) async {
    final files = nodes.where((n) => !n.isDirectory).toList();
    if (files.every((n) => !n.isRemote)) return [for (final n in files) File(n.path)];

    final root = await _cacheRoot();
    unawaited(_prune(root));

    final progress = ValueNotifier<double?>(null);
    final status = ValueNotifier<String>('Getting ${files.length == 1 ? 'the file' : '${files.length} files'}…');
    var canceled = false;
    var dialogOpen = false;
    NavigatorState? dialogNavigator;
    final shown = Completer<void>();
    if (context.mounted) {
      dialogOpen = true;
      unawaited(showCupertinoDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) {
          dialogNavigator = Navigator.of(ctx);
          if (!shown.isCompleted) shown.complete();
          return _FetchDialog(
            progress: progress,
            status: status,
            onCancel: () {
              canceled = true;
              Navigator.of(ctx).pop();
            },
          );
        },
      ).then((_) => dialogOpen = false));
    }

    final out = <File>[];
    String? problem;
    try {
      final total = files.fold<int>(0, (sum, n) => sum + (n.isRemote ? n.size : 0));
      var done = 0;
      for (final node in files) {
        if (canceled) break;
        if (!node.isRemote) {
          out.add(File(node.path));
          continue;
        }
        final target = File(cachePathFor(root, node));
        if (await target.exists() && (node.size <= 0 || await target.length() == node.size)) {
          out.add(target);
          done += node.size;
          continue;
        }
        final source = (vfs != null && vfs.providerId == node.remoteStorageId)
            ? vfs
            : await vfsFor(node.remoteStorageId, onStatus: (s) => status.value = s);
        if (source is! NetworkTransfers) {
          problem = "Can't reach the server for \"${node.name}\"";
          break;
        }
        status.value = files.length == 1 ? 'Getting "${node.name}"…' : 'Getting ${out.length + 1} of ${files.length}…';
        await target.parent.create(recursive: true);
        final part = File('${target.path}.part');
        final transfers = source as NetworkTransfers;
        final ok = await transfers.readToLocalFile(
          node.path,
          part,
          onProgress: (sent, _) {
            if (total > 0) progress.value = ((done + sent) / total).clamp(0.0, 1.0);
          },
          isCanceled: () => canceled,
        );
        if (!ok || canceled) {
          await part.delete().catchError((_) => part);
          if (!canceled) problem = 'Could not get "${node.name}": ${transfers.lastTransferError ?? 'the transfer failed'}';
          break;
        }
        await part.rename(target.path);
        done += node.size;
        out.add(target);
      }
    } catch (e) {
      LogService.instance.warn('REMOTE_FILES', 'Fetch failed: $e');
      problem = 'Could not get the file: $e';
    } finally {
      if (dialogOpen && !canceled) {
        // The popup may not be on screen yet when the copy was already here
        await shown.future.timeout(const Duration(seconds: 2), onTimeout: () {});
        if (dialogOpen && dialogNavigator?.mounted == true) dialogNavigator!.pop();
      }
      // The popup may still be drawing its last frame
      Future<void>.delayed(const Duration(seconds: 1), () {
        progress.dispose();
        status.dispose();
      });
    }

    if (canceled) return null;
    if (problem != null) {
      if (context.mounted) {
        AeroToast.show(
          context,
          message: problem,
          tone: AeroToastTone.error,
          position: onTop ? AeroToastPosition.top : AeroToastPosition.bottom,
          topOffset: onTop ? MediaQuery.of(context).padding.top + 64 : null,
        );
      }
      return null;
    }
    return out;
  }

  /// A node for the local copy of [remote], so screens that read files directly can show it.
  static VfsNode localNode(VfsNode remote, File copy) => VfsNode(
        path: copy.path,
        name: remote.name,
        size: remote.size,
        isDirectory: false,
        modified: remote.modified,
        customMimeType: remote.customMimeType,
      );
}

class _FetchDialog extends StatelessWidget {
  final ValueNotifier<double?> progress;
  final ValueNotifier<String> status;
  final VoidCallback onCancel;

  const _FetchDialog({required this.progress, required this.status, required this.onCancel});

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      child: AeroDialog(
        title: const Text('Downloading'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ValueListenableBuilder<String>(
              valueListenable: status,
              builder: (_, s, _) => Text(s, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis),
            ),
            const SizedBox(height: 14),
            ValueListenableBuilder<double?>(
              valueListenable: progress,
              builder: (_, v, _) => v == null
                  ? const CupertinoActivityIndicator()
                  : Column(
                      children: [
                        ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(value: v, minHeight: 6),
                        ),
                        const SizedBox(height: 6),
                        Text('${(v * 100).round()}%', style: const TextStyle(fontSize: 12)),
                      ],
                    ),
            ),
          ],
        ),
        actions: [AeroDialogAction(onPressed: onCancel, child: const Text('Cancel'))],
      ),
    );
  }
}
