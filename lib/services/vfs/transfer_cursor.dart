/// Counts the bytes of a running transfer. Use it instead of a local `int` in async copy loops.
///
/// Dart 3.12 release builds for Android arm64 can cut a local counter that lives across `await`
/// down to 31 bits: past 1 GB, a check like `offset < size` sees a wrong (often negative) value and
/// a finished download is reported as broken. Debug builds and tests on a computer are not affected.
/// The counter has to stay behind calls that are never inlined, or the compiler turns it back into
/// a local variable. Verified in a release build with files from 0.5 to 5 GB.
final class TransferCursor {
  TransferCursor(this._total);

  final int _total;
  int _position = 0;

  @pragma('vm:never-inline')
  int get position => _position;

  /// Bytes to copy next, at most [max]; 0 when done.
  @pragma('vm:never-inline')
  int nextLength(int max) {
    final left = _total - _position;
    return left < max ? left : max;
  }

  @pragma('vm:never-inline')
  void advance(int bytes) => _position += bytes;
}
