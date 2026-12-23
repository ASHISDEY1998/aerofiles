import 'dart:io';

import 'package:flutter/services.dart';

class ThumbnailService {
  static final ThumbnailService instance = ThumbnailService._();
  ThumbnailService._();

  static const _channel = MethodChannel('com.aerofiles.app/storage');

  // L1 In-Memory LRU Cache (compact 100-entry limit to prevent memory bloat)
  final Map<String, Uint8List?> _l1Cache = {};
  final List<String> _l1Keys = [];
  static const int _maxL1CacheSize = 100;

  // In-flight deduplication so concurrent widgets never duplicate decode requests
  final Map<String, Future<Uint8List?>> _inFlight = {};

  Future<Uint8List?> getVideoThumbnail(String path) => _getThumbnail(path, 'getVideoThumbnail', filePath: path);

  /// Native image decode. Handles formats Flutter's built-in codec cannot
  /// (HEIC/HEIF, TIFF, …). [maxDim] bounds the longest edge — small for list
  /// thumbnails, larger for a full-screen preview. The cache key includes it,
  /// so it never collides with a video thumbnail or a different size.
  Future<Uint8List?> getImageThumbnail(String path, {int maxDim = 320}) =>
      _getThumbnail('img::$maxDim::$path', 'getImageThumbnail', filePath: path, extraArgs: {'maxDim': maxDim});

  Future<Uint8List?> _getThumbnail(String key, String method, {String? filePath, Map<String, dynamic>? extraArgs}) async {
    // Nothing to decode for a local file that isn't there. Also avoids a
    // dangling native call (and its timeout timer) for the fake paths widget
    // tests use. Remote thumbnails pass a URL, which we leave to the channel.
    final localPath = filePath;
    if (localPath != null && localPath.startsWith('/') && !File(localPath).existsSync()) {
      return null;
    }

    // 1. Fast L1 In-Memory Cache Hit
    if (_l1Cache.containsKey(key)) {
      return _l1Cache[key];
    }

    // 2. Request Deduplication: Reuse ongoing fetch if already in flight
    if (_inFlight.containsKey(key)) {
      return _inFlight[key]!;
    }

    final future = _fetchThumbnail(key, method, filePath ?? key, extraArgs);
    _inFlight[key] = future;
    return future;
  }

  Future<Uint8List?> _fetchThumbnail(String key, String method, String path, Map<String, dynamic>? extraArgs) async {
    try {
      // 3. Platform Channel fetches from L2 Persistent Disk Cache or decodes
      final dynamic result = await _channel
          .invokeMethod(method, {'path': path, ...?extraArgs})
          .timeout(const Duration(milliseconds: 8000), onTimeout: () => null);

      final Uint8List? bytes = result is Uint8List ? result : null;

      // 4. Populate L1 Cache with LRU eviction
      if (_l1Keys.length >= _maxL1CacheSize) {
        final oldest = _l1Keys.removeAt(0);
        _l1Cache.remove(oldest);
      }
      _l1Cache[key] = bytes;
      _l1Keys.add(key);

      return bytes;
    } catch (_) {
      return null;
    } finally {
      _inFlight.remove(key);
    }
  }

  /// Clears in-memory L1 cache.
  void clear() {
    _l1Cache.clear();
    _l1Keys.clear();
    _inFlight.clear();
  }

  /// Evicts a specific path from in-memory cache so a fresh thumbnail is generated
  void evict(String path) {
    for (final key in [path, 'img::$path']) {
      _l1Cache.remove(key);
      _l1Keys.remove(key);
      _inFlight.remove(key);
    }
  }

  /// Clears both in-memory L1 and persistent L2 disk cache.
  Future<void> clearAll() async {
    clear();
    try {
      await _channel.invokeMethod('clearThumbnailCache');
    } catch (_) {}
  }
}
