import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../services/media/thumbnail_service.dart';

/// Renders a local image file as a thumbnail.
///
/// Fast path uses Flutter's built-in codec (`Image.file`) for JPEG/PNG/GIF/WebP.
/// When that fails — e.g. HEIC/HEIF, TIFF and other formats Flutter cannot
/// decode — it falls back to the native Android decoder via [ThumbnailService],
/// and finally to [fallback] if nothing can decode the file.
class LocalImageThumb extends StatelessWidget {
  final String path;
  final double? width;
  final double? height;
  final int? cacheWidth;
  final int? cacheHeight;
  final BoxFit fit;
  final Widget fallback;

  const LocalImageThumb({
    super.key,
    required this.path,
    required this.fallback,
    this.width,
    this.height,
    this.cacheWidth,
    this.cacheHeight,
    this.fit = BoxFit.cover,
  });

  @override
  Widget build(BuildContext context) {
    return Image.file(
      File(path),
      width: width,
      height: height,
      fit: fit,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      errorBuilder: (_, _, _) => _NativeFallback(
        path: path,
        width: width,
        height: height,
        fit: fit,
        fallback: fallback,
      ),
    );
  }
}

class _NativeFallback extends StatelessWidget {
  final String path;
  final double? width;
  final double? height;
  final BoxFit fit;
  final Widget fallback;

  const _NativeFallback({
    required this.path,
    required this.width,
    required this.height,
    required this.fit,
    required this.fallback,
  });

  @override
  Widget build(BuildContext context) {
    // Nothing to decode if the file isn't there — also avoids a dangling
    // native call (and its timeout timer) for fake paths in widget tests.
    if (!File(path).existsSync()) return fallback;
    return FutureBuilder<Uint8List?>(
      future: ThumbnailService.instance.getImageThumbnail(path),
      builder: (_, snap) {
        if (snap.connectionState != ConnectionState.done) {
          // Blank while decoding, so the container's background shows rather
          // than a broken-image icon that then flips to the picture.
          return SizedBox(width: width, height: height);
        }
        final bytes = snap.data;
        if (bytes == null) return fallback;
        return Image.memory(
          bytes,
          width: width,
          height: height,
          fit: fit,
          errorBuilder: (_, _, _) => fallback,
        );
      },
    );
  }
}
