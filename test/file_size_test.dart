import 'package:aerofiles/models/file_size.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sizes are written in the unit that fits', () {
    expect(formatBytes(-1), '0 B');
    expect(formatBytes(1000), '1000 B');
    expect(formatBytes(1536), '1.5 KB');
    expect(formatBytes(5 << 20), '5.0 MB');
    expect(formatBytes(16 << 30), '16.00 GB');
    expect(formatBytes(16 << 30, gbDecimals: 1), '16.0 GB');
    expect(formatBytes(1 << 40), '1.00 TB');
  });
}
