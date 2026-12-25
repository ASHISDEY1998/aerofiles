import 'dart:io';

import '../../models/vfs_node.dart';

abstract class VfsProvider {
  String get providerId;
  String get displayName;
  String get rootPath;

  Future<List<VfsNode>> listDirectory(String path);
  Future<VfsNode?> getMetadata(String path);
  Future<bool> createDirectory(String parentPath, String dirName);
  Future<bool> rename(String path, String newName);
  Future<bool> delete(String path, {bool moveToTrash = true});
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress});
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress});
  
  /// Returns a path or streaming URL suitable for media_kit / libmpv hardware playback
  Future<String> getPlaybackUri(String path);
}

/// Lets the transfer queue see why a network copy failed and check what really arrived.
mixin NetworkTransfers {
  /// The error behind the last `false` from a transfer, or null if it worked.
  Object? lastTransferError;

  /// Size of a file on the server, or null if it is missing or cannot be read.
  Future<int?> remoteFileSize(String path);

  /// Downloads a file. Returns false and sets [lastTransferError] if it fails.
  Future<bool> readToLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  });

  /// Uploads a file. Returns false and sets [lastTransferError] if it fails.
  Future<bool> writeLocalFile(
    String remotePath,
    File localFile, {
    void Function(int sent, int total)? onProgress,
    bool Function()? isCanceled,
  });
}

/// A file open for writing at any position.
abstract class WritableFile {
  Future<void> write(List<int> bytes, int offset);
  Future<void> close();
}

/// Servers that can write any part of a file, so a download can go straight to them.
abstract mixin class RandomWrites {
  /// Creates [path] if missing. What is in it stays unless [truncate].
  Future<WritableFile> openForWrite(String path, {required bool truncate});
}
