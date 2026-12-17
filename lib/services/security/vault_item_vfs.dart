import '../../models/vfs_node.dart';
import '../vfs/vfs_provider.dart';
import 'safe_vault_service.dart';

/// Lets the viewers show the temporary decrypted copy of a vault file. Deleting it there deletes the
/// file in the vault, always for good: it must never end up unencrypted in the Recycle Bin.
class VaultItemVfs implements VfsProvider {
  const VaultItemVfs(this.item);

  final VaultItem item;

  @override
  String get providerId => 'vault';
  @override
  String get displayName => 'Safe Vault';
  @override
  String get rootPath => '';

  @override
  Future<String> getPlaybackUri(String path) async => path;

  @override
  Future<bool> delete(String path, {bool moveToTrash = true}) async {
    if (!await SafeVaultService.instance.deletePermanently([item])) return false;
    await SafeVaultService.instance.clearPreviewCache();
    return true;
  }

  @override
  Future<List<VfsNode>> listDirectory(String path) async => [];
  @override
  Future<VfsNode?> getMetadata(String path) async => null;
  @override
  Future<bool> createDirectory(String parentPath, String dirName) async => false;
  @override
  Future<bool> rename(String path, String newName) async => false;
  @override
  Future<bool> copy(String sourcePath, String destPath, {void Function(double)? onProgress}) async => false;
  @override
  Future<bool> move(String sourcePath, String destPath, {void Function(double)? onProgress}) async => false;
}
