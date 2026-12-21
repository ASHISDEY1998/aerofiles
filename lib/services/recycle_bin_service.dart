import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'log_service.dart';
import 'safe_files.dart';

class TrashedItem {
  final String trashId;
  final String originalPath;
  final String name;
  final int size;
  final bool isDirectory;
  final DateTime deletedAt;

  const TrashedItem({
    required this.trashId,
    required this.originalPath,
    required this.name,
    required this.size,
    required this.isDirectory,
    required this.deletedAt,
  });

  Map<String, dynamic> toJson() => {
    'trashId': trashId,
    'originalPath': originalPath,
    'name': name,
    'size': size,
    'isDirectory': isDirectory,
    'deletedAt': deletedAt.toIso8601String(),
  };

  factory TrashedItem.fromJson(Map<String, dynamic> json) => TrashedItem(
    trashId: json['trashId'] as String,
    originalPath: json['originalPath'] as String,
    name: json['name'] as String,
    size: json['size'] as int,
    isDirectory: json['isDirectory'] as bool,
    deletedAt: DateTime.parse(json['deletedAt'] as String),
  );
}

/// Files or folders on the phone that are gone, or that are new, changed or put back ([restored]).
typedef BinChange = ({Set<String> paths, bool restored});

class RecycleBinService {
  static final RecycleBinService instance = RecycleBinService();
  static const MethodChannel _storageChannel = MethodChannel('com.aerofiles.app/storage');

  late Directory _trashDir;
  late JsonListFile _index;
  Future<void>? _ready;
  final List<TrashedItem> _items = [];
  final List<TrashedItem> _recentlyTrashed = [];

  List<TrashedItem> get items => List.unmodifiable(_items);
  List<TrashedItem> get recentlyTrashed => List.unmodifiable(_recentlyTrashed);

  final _changes = StreamController<BinChange>.broadcast();

  /// Every change AeroFiles makes to files on the phone, in the bin or not, so open screens can
  /// show it without being reopened. Transfers report
  /// when they finish instead.
  Stream<BinChange> get onChanged => _changes.stream;

  void _announce(Set<String> paths, {required bool restored}) {
    if (paths.isNotEmpty) _changes.add((paths: paths, restored: restored));
  }

  static void announceRemoved(Iterable<String> paths) =>
      instance._announce(paths.toSet(), restored: false);

  void clearRecentlyTrashed() => _recentlyTrashed.clear();

  Future<int> restoreRecentlyTrashed() async {
    final restored = <String>{};
    final toRestore = List<TrashedItem>.from(_recentlyTrashed);
    _recentlyTrashed.clear();
    for (final item in toRestore) {
      final target = await _restoreItem(item);
      if (target != null) restored.add(target);
    }
    _announce(restored, restored: true);
    return restored.length;
  }

  /// Tells the gallery and AeroFiles' own screens that [filePath] is new, changed or gone.
  static Future<void> notifyMediaScanner(String filePath) {
    final exists = FileSystemEntity.typeSync(filePath) != FileSystemEntityType.notFound;
    instance._announce({filePath}, restored: exists);
    return _scan(filePath);
  }

  static Future<void> _scan(String filePath) async {
    try {
      if (Platform.isAndroid) {
        await _storageChannel.invokeMethod('scanFile', {'path': filePath});
      }
    } catch (_) {}
  }

  Future<void> init() => _ready ??= _init();

  Future<void> _init() async {
    // Prefer same-mount storage /storage/emulated/0/.aerofiles_trash for instant atomic rename
    const extStorage = '/storage/emulated/0';
    if (await Directory(extStorage).exists()) {
      try {
        await _open(Directory(p.join(extStorage, '.aerofiles_trash')));
        await _takeOverFallbackBin();
        return;
      } catch (e) {
        LogService.instance.warn('RECYCLE_BIN', 'Shared storage bin not available: $e');
      }
    }
    await _open(await _fallbackDir());
  }

  Future<Directory> _fallbackDir() async =>
      Directory(p.join((await getApplicationDocumentsDirectory()).path, '.aerofiles_trash'));

  Future<void> _open(Directory dir) async {
    await dir.create(recursive: true);
    final index = JsonListFile(File(p.join(dir.path, 'metadata.json')));
    final loaded = _parse(await index.read());
    final lost = await _findUnlisted(dir, loaded);
    _trashDir = dir;
    _index = index;
    _items
      ..clear()
      ..addAll([...loaded, ...lost]);
    if (lost.isNotEmpty) {
      LogService.instance.info('RECYCLE_BIN', 'Found ${lost.length} files missing from the list');
      await _saveMetadata();
    }
  }

  static List<TrashedItem> _parse(List<dynamic> list) {
    final items = <TrashedItem>[];
    for (final entry in list) {
      try {
        items.add(TrashedItem.fromJson(entry as Map<String, dynamic>));
      } catch (_) {}
    }
    return items;
  }

  /// Files in the bin that the list does not know, so they could neither be restored nor deleted.
  /// Where they came from is not known: they are restored to Download.
  static Future<List<TrashedItem>> _findUnlisted(Directory dir, List<TrashedItem> known) async {
    final knownIds = {for (final item in known) item.trashId};
    final found = <TrashedItem>[];
    await for (final entity in dir.list(followLinks: false)) {
      final id = p.basename(entity.path);
      final match = RegExp(r'^\d{13}_(.+)$', dotAll: true).firstMatch(id);
      if (match == null || knownIds.contains(id)) continue;
      final isDirectory = entity is Directory;
      found.add(TrashedItem(
        trashId: id,
        originalPath: p.join(p.dirname(dir.path), 'Download', match.group(1)!),
        name: match.group(1)!,
        size: isDirectory ? 0 : (await entity.stat()).size,
        isDirectory: isDirectory,
        // Counts from when it was found, so auto-empty does not remove it before it was seen
        deletedAt: DateTime.now(),
      ));
    }
    return found;
  }

  /// Before storage access was granted, deleted files went to a bin inside the app's own folder.
  Future<void> _takeOverFallbackBin() async {
    try {
      final old = await _fallbackDir();
      if (!await old.exists()) return;
      final items = _parse(await JsonListFile(File(p.join(old.path, 'metadata.json'))).read());
      var moved = 0;
      for (final item in items) {
        final target = p.join(_trashDir.path, item.trashId);
        if (await FileSystemEntity.type(target) != FileSystemEntityType.notFound) continue;
        if (await _moveEntity(p.join(old.path, item.trashId), target, item.isDirectory)) {
          _items.add(item);
          moved++;
        }
      }
      if (moved > 0) await _saveMetadata();
    } catch (e) {
      LogService.instance.warn('RECYCLE_BIN', 'Could not take over the old bin: $e');
    }
  }

  Future<void> _saveMetadata() async {
    try {
      await _index.write([for (final item in _items) item.toJson()]);
    } catch (e) {
      LogService.instance.error('RECYCLE_BIN', 'Could not save the list: $e');
    }
  }

  /// Renames, or copies and deletes if [to] is on another storage.
  Future<bool> _moveEntity(String from, String to, bool isDirectory) async {
    try {
      if (isDirectory) {
        await Directory(from).rename(to);
      } else {
        await File(from).rename(to);
      }
      return true;
    } catch (_) {}
    final FileSystemEntity source = isDirectory ? Directory(from) : File(from);
    final FileSystemEntity copy = isDirectory ? Directory(to) : File(to);
    try {
      if (isDirectory) {
        await _copyDirectory(Directory(from), Directory(to));
      } else {
        await File(from).copy(to);
      }
    } catch (_) {
      // Incomplete, and the source is untouched
      await copy.delete(recursive: true).catchError((_) => copy);
      return false;
    }
    try {
      await source.delete(recursive: true);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Moves many files, saving the bin's index in steps instead of once per file.
  /// Returns the paths that were moved.
  Future<Set<String>> moveAllToTrash(
    List<String> paths, {
    void Function(int done)? onProgress,
  }) async {
    final moved = <String>{};
    for (final (index, path) in paths.indexed) {
      if (await _moveToTrash(path, saveIndex: index % 25 == 24)) moved.add(path);
      onProgress?.call(index + 1);
    }
    await _saveMetadata();
    _announce(moved, restored: false);
    return moved;
  }

  Future<bool> moveToTrash(String filePath) async {
    final moved = await _moveToTrash(filePath, saveIndex: true);
    if (moved) _announce({filePath}, restored: false);
    return moved;
  }

  Future<bool> _moveToTrash(String filePath, {required bool saveIndex}) async {
    await init();

    try {
      final isDir = await FileSystemEntity.isDirectory(filePath);
      final name = p.basename(filePath);
      final stat = await FileStat.stat(filePath);
      // Same-named files trashed within one millisecond must not overwrite each other
      var stamp = DateTime.now().millisecondsSinceEpoch;
      while (await FileSystemEntity.type(p.join(_trashDir.path, '${stamp}_$name')) !=
          FileSystemEntityType.notFound) {
        stamp++;
      }
      final trashId = '${stamp}_$name';
      final targetPath = p.join(_trashDir.path, trashId);

      if (!await _moveEntity(filePath, targetPath, isDir)) return false;

      final item = TrashedItem(
        trashId: trashId,
        originalPath: filePath,
        name: name,
        size: isDir ? 0 : stat.size,
        isDirectory: isDir,
        deletedAt: DateTime.now(),
      );

      _items.insert(0, item);
      _recentlyTrashed.add(item);
      if (saveIndex) await _saveMetadata();
      await _scan(filePath);
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<bool> restore(TrashedItem item) async => await restoreItem(item) != null;

  /// Puts [item] back and returns where it went, or null if that failed. If something else has
  /// taken its place since, it gets a numbered name next to it.
  Future<String?> restoreItem(TrashedItem item) async {
    final target = await _restoreItem(item);
    if (target != null) _announce({target}, restored: true);
    return target;
  }

  Future<String?> _restoreItem(TrashedItem item) async {
    await init();

    try {
      await Directory(p.dirname(item.originalPath)).create(recursive: true);
      final target = await freePath(item.originalPath, isDirectory: item.isDirectory);
      if (!await _moveEntity(p.join(_trashDir.path, item.trashId), target, item.isDirectory)) {
        return null;
      }

      _items.removeWhere((i) => i.trashId == item.trashId);
      await _saveMetadata();
      await _scan(target);
      return target;
    } catch (_) {
      return null;
    }
  }

  Future<bool> permanentDelete(TrashedItem item) async {
    await init();

    try {
      final trashPath = p.join(_trashDir.path, item.trashId);
      if (item.isDirectory) {
        final d = Directory(trashPath);
        if (await d.exists()) await d.delete(recursive: true);
      } else {
        final f = File(trashPath);
        if (await f.exists()) await f.delete();
      }

      _items.removeWhere((i) => i.trashId == item.trashId);
      await _saveMetadata();
      _announce({trashPath}, restored: false); // The number of items in the bin is on screen too
      return true;
    } catch (_) {
      return false;
    }
  }

  static const keepDuration = Duration(days: 30);

  /// Deletes what has been in the bin for longer than [keepDuration], counted from [since] at the earliest.
  Future<int> deleteExpired({required DateTime since, DateTime? now}) async {
    await init();
    final limit = (now ?? DateTime.now()).subtract(keepDuration);
    if (since.isAfter(limit)) return 0;
    var count = 0;
    for (final item in _items.where((i) => i.deletedAt.isBefore(limit)).toList()) {
      if (await permanentDelete(item)) count++;
    }
    if (count > 0) LogService.instance.info('RECYCLE_BIN', 'Auto-empty deleted $count old items');
    return count;
  }

  Future<void> emptyTrash() async {
    final copy = List<TrashedItem>.from(_items);
    for (final item in copy) {
      await permanentDelete(item);
    }
  }

  Future<void> _copyDirectory(Directory source, Directory destination) async {
    await destination.create(recursive: true);
    await for (final entity in source.list(recursive: false)) {
      if (entity is Directory) {
        final newDirectory = Directory(p.join(destination.path, p.basename(entity.path)));
        await _copyDirectory(entity, newDirectory);
      } else if (entity is File) {
        await entity.copy(p.join(destination.path, p.basename(entity.path)));
      }
    }
  }
}
