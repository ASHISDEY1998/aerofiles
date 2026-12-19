import 'dart:io';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

enum ImageFormat {
  jpg('JPG', 'jpg'),
  png('PNG', 'png'),
  webp('WebP', 'webp');

  const ImageFormat(this.label, this.extension);
  final String label;
  final String extension;
}

/// What to do to a photo. [crop] is left, top, right, bottom from 0 to 1 of the turned photo.
class ImageEdit {
  final int rotate;
  final List<double>? crop;
  final int maxSide;
  final ImageFormat format;
  final int quality;
  final bool removeLocation;

  const ImageEdit({
    this.rotate = 0,
    this.crop,
    this.maxSide = 0,
    this.format = ImageFormat.jpg,
    this.quality = 92,
    this.removeLocation = true,
  });

  Map<String, Object?> toArguments(String input, String output) => {
        'input': input,
        'output': output,
        'rotate': rotate,
        'crop': crop,
        'maxSide': maxSide,
        'format': format.extension,
        'quality': quality,
        'removeLocation': removeLocation,
      };
}

/// Photo editing on Android: rotate, crop, resize, convert (HEIC to JPG) and remove the location.
/// The photo itself is never changed: the result is a new file.
class ImageToolsService {
  ImageToolsService._();

  static const MethodChannel _channel = MethodChannel('com.aerofiles.app/storage');

  /// Formats Android can read to edit.
  static const readable = {'.jpg', '.jpeg', '.png', '.webp', '.heic', '.heif', '.bmp', '.gif'};

  static bool canEdit(String path) => readable.contains(p.extension(path).toLowerCase());

  /// A name next to [input] that is not taken yet: `photo_edited.jpg`, `photo_edited 2.jpg`, ...
  static String outputPathFor(String input, ImageFormat format) {
    final dir = p.dirname(input);
    final base = '${p.basenameWithoutExtension(input)}_edited';
    var candidate = p.join(dir, '$base.${format.extension}');
    var n = 2;
    while (File(candidate).existsSync() || Directory(candidate).existsSync()) {
      candidate = p.join(dir, '$base $n.${format.extension}');
      n++;
    }
    return candidate;
  }

  /// Saves the edited photo as a new file and returns its path. Throws if it could not be saved.
  static Future<String> save(String input, ImageEdit edit) async {
    final output = outputPathFor(input, edit.format);
    try {
      await _channel.invokeMethod('imageEdit', edit.toArguments(input, output));
    } on PlatformException catch (e) {
      throw Exception(e.message ?? 'The photo could not be saved');
    }
    if (!File(output).existsSync()) throw Exception('The photo could not be saved');
    try {
      await _channel.invokeMethod('scanFile', {'path': output});
    } catch (_) {}
    return output;
  }

  /// A copy without the location, in the app's cache, to share. HEIC becomes JPG.
  static Future<String> copyWithoutLocation(String input) async {
    final dir = Directory(p.join((await getTemporaryDirectory()).path, 'share_no_location'));
    if (dir.existsSync()) {
      // Only the last shared photo is kept
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
    try {
      final path = await _channel.invokeMethod<String>('imageWithoutLocation', {'input': input, 'outputDir': dir.path});
      if (path == null) throw Exception('The photo could not be copied');
      return path;
    } on PlatformException catch (e) {
      throw Exception(e.message ?? 'The photo could not be copied');
    }
  }
}
