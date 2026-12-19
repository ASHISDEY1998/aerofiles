/// The part of a file a `Range: bytes=...` header asks for.
class ByteRange {
  const ByteRange(this.start, this.end);

  /// First and last byte, both included.
  final int start;
  final int end;

  int get length => end - start + 1;

  bool get isUnsatisfiable => identical(this, unsatisfiable);

  /// Nothing of the file: answer 416.
  static const unsatisfiable = ByteRange(-1, -2);

  /// What [header] asks of a file of [fileLength] bytes. Null: send the whole file, also for a
  /// header that makes no sense. Only the first of several ranges is served.
  static ByteRange? parse(String? header, int fileLength) {
    if (header == null || fileLength <= 0) return null;
    final value = header.trim();
    if (!value.startsWith('bytes=')) return null;
    final spec = value.substring(6).split(',').first.trim();
    final dash = spec.indexOf('-');
    if (dash < 0) return null;
    final from = spec.substring(0, dash).trim();
    final to = spec.substring(dash + 1).trim();

    if (from.isEmpty) {
      // The last n bytes
      final n = int.tryParse(to);
      if (n == null || n < 0) return null;
      if (n == 0) return unsatisfiable;
      return ByteRange(n >= fileLength ? 0 : fileLength - n, fileLength - 1);
    }
    final start = int.tryParse(from);
    if (start == null || start < 0) return null;
    if (start >= fileLength) return unsatisfiable;
    if (to.isEmpty) return ByteRange(start, fileLength - 1);
    final end = int.tryParse(to);
    if (end == null || end < start) return null;
    return ByteRange(start, end >= fileLength ? fileLength - 1 : end);
  }
}
