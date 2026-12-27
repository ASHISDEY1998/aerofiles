import 'dart:async';
import 'dart:io';
import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import '../models/vfs_node.dart';
import 'background_transfer_service.dart';
import 'log_service.dart';
import 'recycle_bin_service.dart';
import 'safe_files.dart';
import 'settings_service.dart';
import 'vfs/aerolink_vfs.dart';
import 'vfs/folder_error.dart';
import 'vfs/local_vfs.dart';
import 'vfs/sftp_vfs.dart';
import 'vfs/smb_vfs.dart';
import 'vfs/vfs_provider.dart';
import 'vfs/webdav_vfs.dart';

enum TransferStatus {
  pending,
  transferring,
  completed,
  failed,
  paused,
  canceled,
}

class TransferTask {
  final String id;
  final String name;
  final String sourcePath;
  final String destPath;
  final int totalBytes;
  int transferredBytes;
  TransferStatus status;
  final bool isMove;
  final bool isDirectory;
  String? errorMessage;
  bool _retried = false;

  /// Every byte was sent once, so check the destination before ever sending the file again.
  bool _allSent = false;

  /// The destination already held a file of this size, so its size proves nothing.
  bool _sameSizeBefore = false;

  /// Moved by the server itself: there is no original left to delete.
  bool _movedOnServer = false;
  bool _checkedBefore = false;

  /// Set when something is already at [destPath]: the new copy is written beside it under this
  /// path and takes its place only when complete.
  String? _newPath;

  /// Where the bytes are written.
  String get writePath => _newPath ?? destPath;
  double speedBytesPerSec;

  /// Where this file comes from and goes to; transfers queued later may use other servers.
  final VfsProvider? sourceVfs;
  final VfsProvider? targetVfs;

  /// Incremented whenever this task's transferred bytes, speed, or status changes
  /// so individual transfer rows rebuild live without cloning the entire task list.
  final ValueNotifier<int> progressTick = ValueNotifier<int>(0);

  TransferTask({
    required this.id,
    required this.name,
    required this.sourcePath,
    required this.destPath,
    required this.totalBytes,
    this.transferredBytes = 0,
    this.status = TransferStatus.pending,
    required this.isMove,
    this.isDirectory = false,
    this.errorMessage,
    this.speedBytesPerSec = 0,
    this.sourceVfs,
    this.targetVfs,
  });

  bool get isFailedOrPaused =>
      status == TransferStatus.failed || status == TransferStatus.paused;

  bool get isActive =>
      status == TransferStatus.transferring || status == TransferStatus.pending;

  double get progress {
    if (status == TransferStatus.completed) return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  String get formattedTotalSize => _formatBytes(totalBytes);
  String get formattedTransferred => _formatBytes(transferredBytes);

  String get formattedSpeed {
    if (status != TransferStatus.transferring || speedBytesPerSec <= 0) {
      return '';
    }
    return '${_formatBytes(speedBytesPerSec.toInt())}/s';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
    var i = 0;
    double count = bytes.toDouble();
    while (count >= 1024 && i < suffixes.length - 1) {
      count /= 1024;
      i++;
    }
    return '${count.toStringAsFixed(count >= 10 ? 1 : 2)} ${suffixes[i]}';
  }
}

/// A folder being transferred. Its files are separate tasks; this takes care of the folders
/// themselves once they are done.
class _FolderTransfer {
  _FolderTransfer(this.sourcePath, this.sourceVfs, this.targetVfs, this.isMove);

  final String sourcePath;
  final VfsProvider sourceVfs;
  final VfsProvider targetVfs;
  final bool isMove;
  final List<TransferTask> files = [];

  /// Every folder of the source, parents first
  final List<String> sourceFolders = [];

  /// Folders without any content, which no file would create at the target: (parent, name)
  final List<(String, String)> emptyFolders = [];
}

class TransferManagerService {
  static final TransferManagerService instance = TransferManagerService._();
  TransferManagerService._();

  final ValueNotifier<bool> isTransferring = ValueNotifier<bool>(false);
  final ValueNotifier<bool> hasNetworkError = ValueNotifier<bool>(false);
  final ValueNotifier<List<TransferTask>> tasks = ValueNotifier<List<TransferTask>>([]);
  final ValueNotifier<double> overallProgress = ValueNotifier<double>(0.0);
  final ValueNotifier<String> overallSpeed = ValueNotifier<String>('');
  final ValueNotifier<String> overallSummary = ValueNotifier<String>('');

  // Event stream to notify when any batch transfer completes
  final StreamController<void> _onTransferFinished = StreamController<void>.broadcast();
  Stream<void> get onTransferFinished => _onTransferFinished.stream;

  VfsProvider? currentSourceVfs;
  VfsProvider? currentTargetVfs;
  String? currentTargetDirPath;

  final List<_FolderTransfer> _folders = [];
  bool _isProcessing = false;
  bool _cancelCurrentBatch = false;
  Timer? _reconnectTimer;
  static const _maxBackgroundWait = Duration(minutes: 30);

  int _lastBytesSnapshot = 0;
  DateTime _lastSnapshotTime = DateTime.now();

  Future<void> startTransfer({
    required List<VfsNode> items,
    required String targetDirPath,
    required VfsProvider targetVfs,
    required VfsProvider sourceVfs,
    required bool isMove,
  }) async {
    if (items.isEmpty) return;

    currentSourceVfs = sourceVfs;
    currentTargetVfs = targetVfs;
    currentTargetDirPath = targetDirPath;
    _cancelCurrentBatch = false;
    hasNetworkError.value = false;

    LogService.instance.info(
      'TRANSFER_MGR',
      'Enqueuing transfer of ${items.length} items to ${targetVfs.displayName} ($targetDirPath), isMove=$isMove',
    );

    // Expand directories to individual file tasks for granular progress
    final List<TransferTask> newTasks = [];
    // Target path -> source path of everything that is on its way
    final claimed = {
      for (final t in tasks.value)
        if (t.isActive) t.destPath.toLowerCase(): t.sourcePath,
    };
    // The same file to the same folder again (a second tap, or a list that was not refreshed yet)
    final queued = {
      for (final t in tasks.value)
        if (t.isActive) '${t.sourcePath}|${p.dirname(t.destPath)}',
    };
    final alias = SameFolderCheck(targetDirPath, sourceVfs, targetVfs);
    for (final node in items) {
      if (!queued.add('${node.path}|$targetDirPath')) {
        LogService.instance.warn('TRANSFER_MGR', 'Skipping "${node.name}": already on its way to $targetDirPath');
        continue;
      }
      final onServer = isSameServer(sourceVfs, targetVfs);
      if (onServer && (isMove ? _isSameOrInside(targetDirPath, node.path) : _isInside(targetDirPath, node.path))) {
        // Moved into its own folder (nothing to do), or a folder into itself
        LogService.instance.warn('TRANSFER_MGR', 'Skipping "${node.name}": it is already in $targetDirPath');
        continue;
      }
      final destName =
          await _targetName(node, targetDirPath, sourceVfs, targetVfs, isMove, claimed, await alias.holds(node));
      if (destName == null) continue;
      claimed[p.join(targetDirPath, destName).toLowerCase()] = node.path;
      if (node.isDirectory && sourceVfs is LocalVfs) {
        final dir = Directory(node.path);
        if (await dir.exists()) {
          await _expandLocalDirectory(dir, p.join(targetDirPath, destName), isMove, newTasks, sourceVfs, targetVfs);
        }
      } else if (node.isDirectory && sourceVfs is NetworkTransfers && !(isMove && onServer)) {
        // A move on one server stays one task: the server renames the whole folder
        await _expandNetworkDirectory(node, targetDirPath, isMove, newTasks, sourceVfs, targetVfs);
      } else {
        final destPath = p.join(targetDirPath, destName);
        newTasks.add(
          TransferTask(
            id: '${DateTime.now().microsecondsSinceEpoch}_${newTasks.length}',
            name: destName,
            sourcePath: node.path,
            destPath: destPath,
            totalBytes: node.size,
            isMove: isMove,
            isDirectory: node.isDirectory,
            sourceVfs: sourceVfs,
            targetVfs: targetVfs,
          ),
        );
      }
    }

    if (newTasks.isEmpty) {
      // Only empty folders: nothing to wait for
      if (!_isProcessing && _folders.isNotEmpty) {
        await _finishFolders();
        _onTransferFinished.add(null);
      }
      return;
    }

    final updatedList = List<TransferTask>.from(tasks.value)..addAll(newTasks);
    tasks.value = updatedList;
    isTransferring.value = true;
    _updateProgressMetrics();

    if (!_isProcessing) {
      _processQueue(sourceVfs: sourceVfs, targetVfs: targetVfs);
    }
  }

  /// Both sides are the same server (or AeroLink device), so it can move files itself.
  static bool isSameServer(VfsProvider a, VfsProvider b) =>
      a is! LocalVfs && b is! LocalVfs && a.providerId == b.providerId;

  /// [folder] is [path] itself or inside it.
  static bool _isInside(String folder, String path) {
    String clean(String s) => s.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();
    final f = clean(folder);
    final node = clean(path);
    return f == node || f.startsWith('$node/');
  }

  /// [folder] is [path]'s own folder, or [path] itself or inside it.
  static bool _isSameOrInside(String folder, String path) {
    String clean(String s) => s.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();
    final f = clean(folder);
    final node = clean(path);
    final parent = node.contains('/') ? node.substring(0, node.lastIndexOf('/')) : '';
    return f == parent || f == node || f.startsWith('$node/');
  }

  /// The name [node] gets in [targetDirPath], or null if it is moved to where it already is.
  ///
  /// A copy into its own folder, or a second file with the same name (picked from another folder),
  /// gets a numbered name so that it never overwrites the first one.
  Future<String?> _targetName(
    VfsNode node,
    String targetDirPath,
    VfsProvider sourceVfs,
    VfsProvider targetVfs,
    bool isMove,
    Map<String, String> claimed,
    bool itself,
  ) async {
    final destPath = p.join(targetDirPath, node.name);
    if (sourceVfs is LocalVfs && targetVfs is LocalVfs && await isSameEntity(node.path, destPath)) {
      if (isMove) return null;
    } else if (itself) {
      // The "other" server folder is its own: writing this name there would write over the file
      if (isMove) return null;
    } else {
      final claimedBy = claimed[destPath.toLowerCase()];
      if (claimedBy == null || claimedBy == node.path) return node.name;
    }

    if (targetVfs is LocalVfs) {
      return p.basename(await freePath(
        destPath,
        isDirectory: node.isDirectory,
        isTaken: (path) => claimed.containsKey(path.toLowerCase()),
      ));
    }
    var existing = <String>{};
    try {
      existing = {for (final e in await targetVfs.listDirectory(targetDirPath)) e.name.toLowerCase()};
    } catch (_) {
      // Not reachable right now: the transfer itself will report or wait for that
    }
    for (var i = 1;; i++) {
      final name = numberedName(node.name, i, isDirectory: node.isDirectory);
      if (!existing.contains(name.toLowerCase()) &&
          !claimed.containsKey(p.join(targetDirPath, name).toLowerCase())) {
        return name;
      }
    }
  }

  Future<void> _expandLocalDirectory(
    Directory dir,
    String destDir,
    bool isMove,
    List<TransferTask> outTasks,
    VfsProvider sourceVfs,
    VfsProvider targetVfs,
  ) async {
    final folder = _FolderTransfer(dir.path, sourceVfs, targetVfs, isMove);
    final firstTask = outTasks.length;
    final withContent = <String>{};
    folder.sourceFolders.add(dir.path);
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        withContent.add(p.dirname(entity.path));
        if (entity is Directory) {
          folder.sourceFolders.add(entity.path);
        } else if (entity is File) {
          final destPath = p.join(destDir, p.relative(entity.path, from: dir.path));
          final size = await entity.length();
          outTasks.add(
            TransferTask(
              id: '${DateTime.now().microsecondsSinceEpoch}_${outTasks.length}',
              name: p.basename(entity.path),
              sourcePath: entity.path,
              destPath: destPath,
              totalBytes: size,
              isMove: isMove,
              isDirectory: false,
              sourceVfs: sourceVfs,
              targetVfs: targetVfs,
            ),
          );
        }
      }
    } catch (e) {
      LogService.instance.error('TRANSFER_MGR', 'Error expanding directory ${dir.path}: $e');
    }
    for (final path in folder.sourceFolders) {
      if (withContent.contains(path)) continue;
      final target = p.equals(path, dir.path) ? destDir : p.join(destDir, p.relative(path, from: dir.path));
      folder.emptyFolders.add((p.dirname(target), p.basename(target)));
    }
    folder.files.addAll(outTasks.skip(firstTask));
    _folders.add(folder);
  }

  /// Creates the empty folders of finished folder transfers, and removes the emptied ones after a move.
  Future<void> _finishFolders() async {
    final done = <_FolderTransfer>[];
    _folders.removeWhere((folder) {
      final open = folder.files.where((t) => t.status != TransferStatus.completed);
      // Still running, or failed and can be retried
      if (open.any((t) => t.status != TransferStatus.canceled && tasks.value.contains(t))) return false;
      // Canceled, or removed from the list: leave everything as it is
      if (open.isEmpty) done.add(folder);
      return true;
    });

    for (final folder in done) {
      try {
        var allCreated = true;
        for (final (parent, name) in folder.emptyFolders) {
          allCreated = await _ensureFolder(folder.targetVfs, parent, name) && allCreated;
        }
        if (!folder.isMove || !allCreated) continue;
        if (folder.sourceVfs is LocalVfs) {
          for (final path in folder.sourceFolders.reversed) {
            // Not recursive, so a folder that still has something in it stays
            try {
              await Directory(path).delete();
            } on FileSystemException catch (_) {}
          }
        } else {
          await _removeIfEmpty(folder.sourceVfs, folder.sourcePath);
        }
      } catch (e) {
        LogService.instance.warn('TRANSFER_MGR', 'Could not finish folder ${folder.sourcePath}: $e');
      }
    }
  }

  Future<bool> _ensureFolder(VfsProvider vfs, String parent, String name) async {
    if (vfs is LocalVfs) {
      await Directory(p.join(parent, name)).create(recursive: true);
      return true;
    }
    if (await vfs.createDirectory(parent, name)) return true;
    Future<bool> exists() async {
      try {
        return (await vfs.listDirectory(parent)).any((e) => e.isDirectory && e.name == name);
      } catch (_) {
        return false;
      }
    }

    if (await exists()) return true;
    // Servers create one level at a time. Its parents may be missing too
    final above = p.dirname(parent);
    if (above == parent || above == '.' || parent.isEmpty) return false;
    return await _ensureFolder(vfs, above, p.basename(parent)) && await vfs.createDirectory(parent, name);
  }

  /// Deletes a network folder if there is no file left in it or below. Servers may delete folders
  /// with everything in them, so each one is checked right before.
  Future<bool> _removeIfEmpty(VfsProvider vfs, String path) async {
    var empty = true;
    for (final child in await vfs.listDirectory(path)) {
      empty = child.isDirectory && await _removeIfEmpty(vfs, child.path) && empty;
    }
    return empty && await vfs.delete(path, moveToTrash: false);
  }

  /// Adds the files of a network folder. A folder that cannot be read is added itself so that the
  /// transfer list shows it as failed.
  Future<void> _expandNetworkDirectory(
    VfsNode folder,
    String targetBaseDir,
    bool isMove,
    List<TransferTask> outTasks,
    VfsProvider sourceVfs,
    VfsProvider targetVfs, {
    _FolderTransfer? chosen,
  }) async {
    final transfer = chosen ?? _FolderTransfer(folder.path, sourceVfs, targetVfs, isMove);
    final firstTask = outTasks.length;
    // The names come from another device: never let them point outside the target folder
    final folderName = p.basename(folder.name);
    if (folderName.isEmpty || folderName == '.' || folderName == '..') return;
    final destDir = p.join(targetBaseDir, folderName);

    void add(VfsNode node, String destPath) => outTasks.add(
          TransferTask(
            id: '${DateTime.now().microsecondsSinceEpoch}_${outTasks.length}',
            name: node.name,
            sourcePath: node.path,
            destPath: destPath,
            totalBytes: node.isDirectory ? 0 : node.size,
            isMove: isMove,
            isDirectory: node.isDirectory,
            sourceVfs: sourceVfs,
            targetVfs: targetVfs,
          ),
        );

    try {
      final children = await sourceVfs.listDirectory(folder.path);
      if (children.isEmpty) transfer.emptyFolders.add((targetBaseDir, folderName));
      for (final child in children) {
        if (child.isDirectory) {
          await _expandNetworkDirectory(child, destDir, isMove, outTasks, sourceVfs, targetVfs, chosen: transfer);
        } else {
          final name = p.basename(child.name);
          if (name != '.' && name != '..') add(child, p.join(destDir, name));
        }
      }
    } catch (e) {
      LogService.instance.error('TRANSFER_MGR', 'Error reading network folder ${folder.path}: $e');
      add(folder, destDir);
    }
    if (chosen == null) {
      transfer.files.addAll(outTasks.skip(firstTask));
      _folders.add(transfer);
    }
  }

  Future<void> _processQueue({
    required VfsProvider sourceVfs,
    required VfsProvider targetVfs,
  }) async {
    if (_isProcessing) return;
    _isProcessing = true;
    _lastSnapshotTime = DateTime.now();
    _lastBytesSnapshot = 0;

    try {
      while (true) {
        TransferTask? current;
        for (final t in tasks.value) {
          if (t.status == TransferStatus.pending) {
            current = t;
            break;
          }
        }

        if (current == null || _cancelCurrentBatch) {
          break;
        }

        final source = current.sourceVfs ?? sourceVfs;
        final target = current.targetVfs ?? targetVfs;
        current.status = TransferStatus.transferring;
        current.errorMessage = null;
        current.speedBytesPerSec = 0;
        if (!current._allSent) current.transferredBytes = 0;
        _lastBytesSnapshot = current.transferredBytes;
        _lastSnapshotTime = DateTime.now();
        current.progressTick.value++;
        tasks.value = List.from(tasks.value);
        _updateProgressMetrics(activeTask: current);

        try {
          final networkVfs = [source, target].whereType<NetworkTransfers>().firstOrNull;
          if (!current._checkedBefore) {
            final before = await _sizeAt(target, current.destPath);
            // Writing straight over it would lose it if the copy then stops halfway
            if (before != null && !current.isDirectory) {
              current._newPath =
                  p.join(p.dirname(current.destPath), 'aerofiles-${DateTime.now().microsecondsSinceEpoch}.part');
            }
            current._sameSizeBefore = current._newPath == null && before != null && before == current.totalBytes;
            current._checkedBefore = true;
          }

          // A move on this phone whose file is already at the new place (moved before): done
          var gone = false;
          if (current.isMove && source is LocalVfs && target is LocalVfs && !await File(current.sourcePath).exists()) {
            final arrived = await _sizeAt(target, current.destPath);
            if (arrived != null && arrived == current.totalBytes) {
              LogService.instance.warn('TRANSFER_MGR', '"${current.name}" was already moved to ${current.destPath}');
              current._allSent = true;
              current._newPath = null; // Nothing to write
            } else {
              current.errorMessage = 'The file is no longer in its folder. It may have been moved or deleted';
              gone = true;
            }
          }

          // After an interruption at the very end the file may already be there
          // Moved by the server already, only the swap with the old file is left
          var success = current._movedOnServer || (current._allSent && await _hasArrived(current, target));
          if (!success && !gone) {
            current._allSent = false;
            success = await _executeTransfer(
              task: current,
              sourceVfs: source,
              targetVfs: target,
            );
            current._allSent = current.totalBytes > 0 && current.transferredBytes >= current.totalBytes;
            if (!success && current._allSent && current.status == TransferStatus.transferring) {
              // Some servers report an error although the whole file was saved
              _resetConnections(current);
              success = await _hasArrived(current, target);
              if (success) {
                LogService.instance.warn(
                  'TRANSFER_MGR',
                  '"${current.name}" arrived complete despite: ${networkVfs?.lastTransferError}',
                );
              }
            }
          }
          final error = networkVfs?.lastTransferError;

          if (success &&
              (networkVfs != null || current.isMove) &&
              current.status == TransferStatus.transferring) {
            // A move deletes the original next, so make sure nothing is missing
            final sent = await _sizeAt(source, current.sourcePath);
            final arrived = await _sizeAt(target, current.writePath);
            if (sent != null && arrived != null && sent != arrived) {
              success = false;
              current._allSent = false;
              current.errorMessage = 'The copy is incomplete${current.isMove ? '. The original was kept' : ''}';
            }
          }

          if (success &&
              current._newPath != null &&
              !_cancelCurrentBatch &&
              current.status == TransferStatus.transferring &&
              !await _takePlace(target, current)) {
            success = false;
            current._allSent = false;
            current.errorMessage = 'Could not replace the old file, which was kept. '
                'The new copy is beside it as ${p.basename(current.writePath)}';
          } else if (_cancelCurrentBatch || current.status == TransferStatus.canceled) {
            current.status = TransferStatus.canceled;
            await _dropNewCopy(target, current);
          }

          if (_cancelCurrentBatch || current.status == TransferStatus.canceled) {
            current.status = TransferStatus.canceled;
          } else if (success) {
            current.status = TransferStatus.completed;
            current.transferredBytes = current.totalBytes;

            // Safe Move: ONLY delete source file after remote upload verified!
            if (current.isMove && !current._movedOnServer) {
              try {
                if (!await source.delete(current.sourcePath, moveToTrash: false)) {
                  throw Exception('the original could not be deleted');
                }
                if (source is LocalVfs) {
                  await RecycleBinService.notifyMediaScanner(current.sourcePath);
                }
                LogService.instance.info('TRANSFER_MGR', 'Moved: safely deleted local source ${current.sourcePath}');
              } catch (e) {
                LogService.instance.warn('TRANSFER_MGR', 'Could not delete source after copy: $e');
              }
            }
          } else if (current.errorMessage == null &&
              (source is! LocalVfs || target is! LocalVfs) &&
              !await _isReachable(source, target)) {
            // Network providers report a dropped connection as a plain failure
            if (_cancelCurrentBatch || current.status == TransferStatus.canceled) {
              current.status = TransferStatus.canceled;
            } else {
              _pauseForNetwork(current);
              break;
            }
          } else if (current.errorMessage == null &&
              !current._retried &&
              !current._allSent &&
              current.status == TransferStatus.transferring &&
              error != null &&
              _isDroppedConnection(error)) {
            // A short Wi-Fi drop leaves a dead connection behind: reconnect and try once more
            LogService.instance.warn('TRANSFER_MGR', 'Connection dropped, retrying "${current.name}": $error');
            current._retried = true;
            current.status = TransferStatus.pending;
            _resetConnections(current);
          } else {
            current.status = TransferStatus.failed;
            // A copy that could not be swapped in is kept: the message names it
            if (current.errorMessage == null) await _dropNewCopy(target, current);
            current.errorMessage ??= _describeError(error);
            LogService.instance.error('TRANSFER_MGR', 'Failed "${current.name}": $error');
          }
        } catch (e, st) {
          LogService.instance.error('TRANSFER_MGR', 'Exception on task ${current.name}: $e', e, st);
          if (_isNetworkException(e)) {
            _pauseForNetwork(current);
            break; // Pause queue execution until network recovers
          } else {
            current.status = TransferStatus.failed;
            current.errorMessage = e.toString().replaceFirst('Exception: ', '');
          }
        }

        current.progressTick.value++;
        tasks.value = List.from(tasks.value);
        _updateProgressMetrics();
      }
    } catch (e, st) {
      LogService.instance.error('TRANSFER_MGR', 'Unexpected queue processing error: $e', e, st);
    } finally {
      _isProcessing = false;
      await _finishFolders();
      if (hasNetworkError.value) {
        // Stay alive in the background so the transfer resumes by itself
        tasks.value = List.from(tasks.value);
        _updateProgressMetrics();
      } else {
        await _stopBackground();
      }
      _onTransferFinished.add(null);

      // Check if any task failed or is paused
      final hasErrors = tasks.value.any((t) => t.isFailedOrPaused);
      final hasActive = tasks.value.any((t) => t.isActive);

      if (hasErrors || hasActive) {
        // Keep the bubble active and visible! Do NOT hide!
        isTransferring.value = true;
      } else {
        // All tasks completed successfully! Show completed badge for 2.5s then dismiss
        Future.delayed(const Duration(milliseconds: 2500), () {
          final stillHasErrors = tasks.value.any((t) => t.isFailedOrPaused);
          final stillActive = tasks.value.any((t) => t.isActive);
          if (!stillHasErrors && !stillActive) {
            isTransferring.value = false;
          }
        });
      }
    }
  }

  void _pauseForNetwork(TransferTask task) {
    task.status = TransferStatus.paused;
    task.errorMessage = 'Network connection interrupted. Waiting to resume...';
    task.progressTick.value++;
    hasNetworkError.value = true;
    _resetConnections(task);
    _startNetworkReconnectionWatcher(task);
  }

  void _resetConnections(TransferTask task) {
    for (final vfs in [task.sourceVfs ?? currentSourceVfs, task.targetVfs ?? currentTargetVfs]) {
      if (vfs is SmbVfs) vfs.resetConnection();
      if (vfs is SftpVfs) vfs.resetConnection();
    }
  }

  Future<void> _stopBackground() {
    final done = tasks.value.where((t) => t.status == TransferStatus.completed).length;
    final failed = tasks.value.where((t) => t.isFailedOrPaused).length;
    if (done == 0 && failed == 0) return BackgroundTransferService.stop();
    return BackgroundTransferService.stop(
      title: failed > 0 ? 'Transfer finished with errors' : 'Transfer complete',
      content: [
        '$done ${done == 1 ? 'file' : 'files'} transferred',
        if (failed > 0) '$failed not transferred',
      ].join(', '),
    );
  }

  /// Puts the complete new copy where the old file is. The old one goes only after that worked.
  Future<bool> _takePlace(VfsProvider vfs, TransferTask task) async {
    final newPath = task._newPath!;
    final name = p.basename(task.destPath);
    try {
      if (vfs is LocalVfs) {
        await File(newPath).rename(task.destPath); // Replaces in one step
        await RecycleBinService.notifyMediaScanner(task.destPath);
      } else {
        final aside = 'aerofiles-${DateTime.now().microsecondsSinceEpoch}.old';
        if (!await vfs.rename(task.destPath, aside)) return false;
        final asidePath = p.join(p.dirname(task.destPath), aside);
        if (!await vfs.rename(newPath, name)) {
          await vfs.rename(asidePath, name);
          return false;
        }
        if (!await vfs.delete(asidePath, moveToTrash: false)) {
          LogService.instance.warn('TRANSFER_MGR', 'The replaced file is still there as $aside');
        }
      }
      task._newPath = null;
      return true;
    } catch (e) {
      LogService.instance.warn('TRANSFER_MGR', 'Could not replace "$name": $e');
      return false;
    }
  }

  /// Removes an unfinished new copy. One the server moved there is the only copy, and stays.
  Future<void> _dropNewCopy(VfsProvider vfs, TransferTask task) async {
    final path = task._newPath;
    if (path == null || task._movedOnServer) return;
    try {
      if (vfs is LocalVfs) {
        if (await File(path).exists()) await File(path).delete();
      } else {
        await vfs.delete(path, moveToTrash: false);
      }
    } catch (e) {
      LogService.instance.warn('TRANSFER_MGR', 'Could not remove the unfinished $path: $e');
    }
  }

  Future<int?> _sizeAt(VfsProvider vfs, String path) async {
    try {
      if (vfs is NetworkTransfers) {
        return await (vfs as NetworkTransfers).remoteFileSize(path).timeout(const Duration(seconds: 15));
      }
      final file = File(path);
      return await file.exists() ? await file.length() : null;
    } catch (_) {
      return null;
    }
  }

  /// Whether the complete file is at the destination. Servers may need a moment to finish saving.
  Future<bool> _hasArrived(TransferTask task, VfsProvider target) async {
    if (task._sameSizeBefore) return false;
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 2));
      if (_cancelCurrentBatch || task.status == TransferStatus.canceled) return false;
      if (await _sizeAt(target, task.writePath) == task.totalBytes) return true;
    }
    return false;
  }

  bool _isDroppedConnection(Object error) {
    if (error is Smb2Exception) return error.isConnectionError;
    // Disk errors also mention "file" and "path" names, which must not be searched for keywords
    if (error is FileSystemException) return false;
    return _isNetworkException(error) || error.toString().toLowerCase().contains('connection');
  }

  String _describeError(Object? error) {
    if (error == null) return 'Transfer failed';
    if (error is FileSystemException) {
      final reason = switch (error.osError?.errorCode) {
        28 => 'Not enough free storage on this device',
        27 => 'File is too large for this storage',
        13 || 1 => 'No permission to use this folder or file',
        _ => error.osError?.message ?? error.message,
      };
      return reason;
    }
    if (error is Smb2Exception) {
      return switch (error.type) {
        Smb2ErrorType.diskFull => 'The server is out of storage',
        Smb2ErrorType.accessDenied || Smb2ErrorType.auth => 'The server refused access',
        Smb2ErrorType.fileNotFound => 'File or folder not found on the server',
        Smb2ErrorType.connection || Smb2ErrorType.timeout => 'The connection to the server was lost',
        _ => 'Server error: ${error.message}',
      };
    }
    final status = FolderException.httpStatus(error);
    if (status != null) {
      return switch (status) {
        401 || 403 => 'The server refused access (HTTP $status)',
        413 => 'The server does not accept files this large (HTTP 413)',
        507 => 'The server is out of storage (HTTP 507)',
        _ => 'The server reported an error (HTTP $status)',
      };
    }
    return 'Server error: ${error.toString().replaceFirst('Exception: ', '').split('\n').first}';
  }

  bool _isNetworkException(dynamic e) {
    if (e is SocketException || e is TimeoutException) return true;
    final str = e.toString().toLowerCase();
    return str.contains('socket') ||
        str.contains('connection refused') ||
        str.contains('connection closed') ||
        str.contains('broken pipe') ||
        str.contains('network is unreachable') ||
        str.contains('connection timed out') ||
        str.contains('smb2exception') ||
        str.contains('sshexception') ||
        str.contains('client not connected') ||
        str.contains('handshake failed');
  }

  void _startNetworkReconnectionWatcher(TransferTask paused) {
    _reconnectTimer?.cancel();
    final waitingSince = DateTime.now();
    var background = true;
    LogService.instance.info('TRANSFER_MGR', 'Starting automatic network reconnection watcher...');
    _reconnectTimer = Timer.periodic(const Duration(seconds: 4), (timer) async {
      if (!hasNetworkError.value) {
        timer.cancel();
        return;
      }

      if (background && DateTime.now().difference(waitingSince) > _maxBackgroundWait) {
        // Keep checking while the app is open, but stop holding the phone awake for it
        background = false;
        await _stopBackground();
      }

      final isOnline = await _isReachable(
        paused.sourceVfs ?? currentSourceVfs,
        paused.targetVfs ?? currentTargetVfs,
      );
      // The user may have cancelled or resumed during the check
      if (!timer.isActive || !hasNetworkError.value) return;
      if (isOnline) {
        LogService.instance.info('TRANSFER_MGR', 'Target network is back online! Automatically resuming transfers...');
        timer.cancel();
        _reconnectTimer = null;
        resumeTransfers();
      }
    });
  }

  /// Whether the server(s) of a transfer accept connections right now.
  Future<bool> _isReachable(VfsProvider? source, VfsProvider? target) async {
    try {
      var probed = false;
      for (final vfs in [source, target]) {
        final (String, int)? server = switch (vfs) {
          SmbVfs() => (vfs.connection.host, vfs.connection.port),
          SftpVfs() => (vfs.connection.host, vfs.connection.port),
          WebDavVfs() => (vfs.connection.host, vfs.connection.port),
          AeroLinkVfs() => (vfs.device.ip, vfs.device.securePort ?? vfs.device.port),
          _ => null,
        };
        if (server == null) continue;
        final socket = await Socket.connect(
          server.$1,
          server.$2,
          timeout: const Duration(seconds: 2),
        );
        socket.destroy();
        probed = true;
      }
      if (probed) return true;

      final res = await InternetAddress.lookup('dns.google').timeout(const Duration(seconds: 2));
      return res.isNotEmpty && res.first.rawAddress.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  void _stopWaitingIfNothingPaused() {
    if (!hasNetworkError.value || tasks.value.any((t) => t.isFailedOrPaused || t.isActive)) return;
    hasNetworkError.value = false;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    BackgroundTransferService.stop();
  }

  void resumeTransfers() {
    hasNetworkError.value = false;
    _cancelCurrentBatch = false;

    // Reset paused or failed tasks back to pending
    for (final t in tasks.value) {
      if (t.status == TransferStatus.paused || t.status == TransferStatus.failed) {
        t.status = TransferStatus.pending;
        t.errorMessage = null;
      }
    }

    tasks.value = List.from(tasks.value);
    isTransferring.value = true;
    _updateProgressMetrics();

    if (currentSourceVfs != null && currentTargetVfs != null) {
      _processQueue(sourceVfs: currentSourceVfs!, targetVfs: currentTargetVfs!);
    }
  }

  void retryTask(String id) {
    for (final t in tasks.value) {
      if (t.id == id) {
        t.status = TransferStatus.pending;
        t.errorMessage = null;
        break;
      }
    }
    tasks.value = List.from(tasks.value);
    isTransferring.value = true;
    _updateProgressMetrics();

    if (currentSourceVfs != null && currentTargetVfs != null) {
      _processQueue(sourceVfs: currentSourceVfs!, targetVfs: currentTargetVfs!);
    }
  }

  Future<bool> _executeTransfer({
    required TransferTask task,
    required VfsProvider sourceVfs,
    required VfsProvider targetVfs,
  }) async {
    LogService.instance.info(
      'TRANSFER_MGR',
      'Transferring "${task.name}" (${task.formattedTotalSize}) -> ${task.destPath}',
    );

    // On one server: the server moves or copies it itself, without passing it through the phone
    if (isSameServer(sourceVfs, targetVfs)) {
      final done = task.isMove
          ? await sourceVfs.move(task.sourcePath, task.writePath)
          : await sourceVfs.copy(task.sourcePath, task.writePath);
      if (done) {
        task._movedOnServer = task.isMove;
        _onChunkTransferred(task, task.totalBytes, task.totalBytes);
        return true;
      }
      if (task.isDirectory) {
        task.errorMessage = 'The server could not move this folder';
        return false;
      }
      // Not possible on this server (SMB copy, another share): through the phone below
    }

    if (task.isDirectory && sourceVfs is NetworkTransfers) {
      task.errorMessage = 'This folder could not be read';
      return false;
    }

    void onProgress(int sent, int total) => _onChunkTransferred(task, sent, total);
    bool isCanceled() => _cancelCurrentBatch || task.status == TransferStatus.canceled;

    // Phone -> network
    if (sourceVfs is LocalVfs && targetVfs is NetworkTransfers) {
      final localFile = File(task.sourcePath);
      if (!await localFile.exists()) {
        task.errorMessage = 'Local source file not found';
        return false;
      }
      final ok = await (targetVfs as NetworkTransfers)
          .writeLocalFile(task.writePath, localFile, onProgress: onProgress, isCanceled: isCanceled);
      if (!ok) return false;
      return _verifySize(task, targetVfs as NetworkTransfers, await localFile.length());
    }

    // Network -> phone
    if (sourceVfs is NetworkTransfers && targetVfs is LocalVfs) {
      return await (sourceVfs as NetworkTransfers)
          .readToLocalFile(task.sourcePath, File(task.writePath), onProgress: onProgress, isCanceled: isCanceled);
    }

    // Phone -> phone
    if (sourceVfs is LocalVfs && targetVfs is LocalVfs) {
      final ok = await targetVfs.copy(
        task.sourcePath,
        task.writePath,
        onProgress: (pct) {
          if (isCanceled()) throw Exception('Transfer canceled by user');
          final sent = (pct * task.totalBytes).toInt();
          _onChunkTransferred(task, sent, task.totalBytes);
        },
      );
      return ok;
    }

    // Network -> network: through a temporary file on this phone
    if (sourceVfs is NetworkTransfers && targetVfs is NetworkTransfers) {
      return _relay(task, sourceVfs as NetworkTransfers, targetVfs as NetworkTransfers, isCanceled);
    }

    task.errorMessage = 'This copy is not supported';
    return false;
  }

  /// When "Verify copies" is on, confirms the file that landed on the server is the size we sent.
  /// Catches transfers cut short by a dropped connection. A verification that cannot run (size
  /// unavailable, or an error) does not fail an otherwise-finished copy.
  Future<bool> _verifySize(TransferTask task, NetworkTransfers target, int expected) async {
    if (!SettingsService.instance.verifyCopies || task.isDirectory) return true;
    try {
      final actual = await target.remoteFileSize(task.writePath).timeout(const Duration(seconds: 20));
      if (actual != null && actual != expected) {
        task.errorMessage = 'The copy did not finish correctly (expected $expected bytes, found $actual). Please try again.';
        return false;
      }
    } catch (_) {
      // Verification itself failed to run — leave the copy as it is.
    }
    return true;
  }

  /// Downloads to a temporary file, uploads it, and deletes it. Progress counts both halves.
  Future<bool> _relay(
    TransferTask task,
    NetworkTransfers source,
    NetworkTransfers target,
    bool Function() isCanceled,
  ) async {
    final dir = Directory(p.join(Directory.systemTemp.path, 'aerofiles_relay'));
    final temp = File(p.join(dir.path, '${task.id}_${p.basename(task.name)}'));
    final total = task.totalBytes;
    try {
      await dir.create(recursive: true);
      final read = await source.readToLocalFile(
        task.sourcePath,
        temp,
        onProgress: (sent, all) => _onChunkTransferred(task, sent ~/ 2, total),
        isCanceled: isCanceled,
      );
      if (!read) {
        task.errorMessage ??= _describeError(source.lastTransferError);
        return false;
      }
      final size = await temp.length();
      final written = await target.writeLocalFile(
        task.writePath,
        temp,
        onProgress: (sent, all) => _onChunkTransferred(task, size ~/ 2 + sent ~/ 2, total),
        isCanceled: isCanceled,
      );
      if (!written) {
        task.errorMessage ??= _describeError(target.lastTransferError);
        return false;
      }
      return _verifySize(task, target, size);
    } catch (e) {
      task.errorMessage ??= e.toString().replaceFirst('Exception: ', '');
      return false;
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }

  void _onChunkTransferred(TransferTask task, int sent, int total) {
    task.transferredBytes = sent;

    final now = DateTime.now();
    final elapsedMs = now.difference(_lastSnapshotTime).inMilliseconds;
    if (elapsedMs >= 200 || sent >= total) {
      final bytesDiff = sent - _lastBytesSnapshot;
      if (bytesDiff > 0 && elapsedMs > 0) {
        task.speedBytesPerSec = (bytesDiff / (elapsedMs / 1000.0));
      }
      _lastBytesSnapshot = sent;
      _lastSnapshotTime = now;
      _updateProgressMetrics(activeTask: task);
      task.progressTick.value++;
    }
  }

  void _updateProgressMetrics({TransferTask? activeTask}) {
    final list = tasks.value;
    if (list.isEmpty) {
      overallProgress.value = 0.0;
      overallSpeed.value = '';
      overallSummary.value = '';
      return;
    }

    int totalBytes = 0;
    int transferredBytes = 0;
    int completedCount = 0;
    int failedCount = 0;

    for (final t in list) {
      totalBytes += t.totalBytes;
      if (t.status != TransferStatus.failed) transferredBytes += t.transferredBytes;
      if (t.status == TransferStatus.completed) {
        completedCount++;
      } else if (t.isFailedOrPaused) {
        failedCount++;
      }
    }

    final overall = totalBytes > 0 ? (transferredBytes / totalBytes).clamp(0.0, 1.0) : 0.0;
    overallProgress.value = overall;

    final speedStr = activeTask != null ? activeTask.formattedSpeed : '';
    overallSpeed.value = speedStr;

    if (failedCount > 0) {
      overallSummary.value = '$completedCount completed • $failedCount failed/paused';
    } else {
      overallSummary.value = '$completedCount of ${list.length} transferred';
    }

    _updateBackground(list, activeTask, overall, failedCount, speedStr);
  }

  void _updateBackground(
    List<TransferTask> list,
    TransferTask? activeTask,
    double overall,
    int failedCount,
    String speedStr,
  ) {
    // Only a running or network-paused queue may hold the app alive
    if (!_isProcessing && !hasNetworkError.value) return;
    final percent = (overall * 100).toInt();
    if (hasNetworkError.value) {
      BackgroundTransferService.update(
        title: 'Transfer paused ($percent%)',
        content: 'Waiting for the network. It resumes by itself.',
        percent: percent,
        waiting: true,
      );
      return;
    }
    final failed = failedCount > 0 ? ', $failedCount failed' : '';
    BackgroundTransferService.update(
      title: 'Transferring ${list.length} file${list.length == 1 ? '' : 's'} ($percent%$failed)',
      content: [
        if (speedStr.isNotEmpty) speedStr,
        activeTask?.name ?? overallSummary.value,
      ].join(' • '),
      percent: percent,
    );
  }

  void cancelTask(String id) {
    for (final t in tasks.value) {
      if (t.id == id) {
        if (t.status != TransferStatus.transferring && t.targetVfs != null) unawaited(_dropNewCopy(t.targetVfs!, t));
        t.status = TransferStatus.canceled;
        t.progressTick.value++;
        break;
      }
    }
    tasks.value = List.from(tasks.value);
    _stopWaitingIfNothingPaused();
    _updateProgressMetrics();
  }

  void cancelAll() {
    _cancelCurrentBatch = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    hasNetworkError.value = false;

    for (final t in tasks.value) {
      if (t.status == TransferStatus.pending ||
          t.status == TransferStatus.transferring ||
          t.status == TransferStatus.paused) {
        if (t.status != TransferStatus.transferring && t.targetVfs != null) unawaited(_dropNewCopy(t.targetVfs!, t));
        t.status = TransferStatus.canceled;
        t.progressTick.value++;
      }
    }
    tasks.value = List.from(tasks.value);
    _updateProgressMetrics();
    BackgroundTransferService.stop();
    isTransferring.value = false;
  }

  void clearFinished() {
    tasks.value = tasks.value
        .where((t) => t.status == TransferStatus.pending || t.status == TransferStatus.transferring)
        .toList();
    _stopWaitingIfNothingPaused();
    _updateProgressMetrics();
    if (tasks.value.isEmpty) {
      isTransferring.value = false;
    }
  }
}

/// Two saved entries can reach one folder, such as a server saved once by its home address and
/// once by its Tailscale address. Copying "from one to the other" there writes a file over
/// itself, and a move would then delete it.
class SameFolderCheck {
  SameFolderCheck(this.targetDir, this.source, this.target);
  final String targetDir;
  final VfsProvider source;
  final VfsProvider target;

  Set<String>? _inTarget;
  final Map<String, bool> _same = {};

  /// Whether [node] already is in [targetDir], although the two look like different servers.
  Future<bool> holds(VfsNode node) async {
    if (source is! NetworkTransfers || target is! NetworkTransfers) return false;
    if (TransferManagerService.isSameServer(source, target)) return false; // Compared by path
    try {
      _inTarget ??= {for (final e in await target.listDirectory(targetDir)) e.name.toLowerCase()};
    } catch (_) {
      return false; // Nothing can be written there either
    }
    if (!_inTarget!.contains(node.name.toLowerCase())) return false;
    final path = node.path.replaceAll(RegExp(r'/+$'), '');
    var parent = p.posix.dirname(path);
    if (parent == '.') parent = '';
    return _same[parent] ??= await _shows(parent);
  }

  /// A folder made in the target shows up in [parent] only if both are one folder.
  Future<bool> _shows(String parent) async {
    final marker = 'aerofiles-check-${DateTime.now().microsecondsSinceEpoch}';
    if (!await target.createDirectory(targetDir, marker)) return false;
    try {
      return (await source.listDirectory(parent)).any((e) => e.name == marker);
    } catch (e) {
      LogService.instance.warn('TRANSFER_MGR', 'Could not compare $parent with $targetDir: $e');
      return true; // Unsure: keeping the original is the safe side
    } finally {
      await target.delete(p.posix.join(targetDir, marker), moveToTrash: false);
    }
  }
}
