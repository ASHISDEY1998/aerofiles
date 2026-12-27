/// A size as the app writes it: "512 B", "1.5 KB", "20.0 MB", "3.25 GB", "1.20 TB".
String formatBytes(int bytes, {int gbDecimals = 2}) {
  if (bytes <= 0) return '0 B';
  if (bytes < 1 << 10) return '$bytes B';
  if (bytes < 1 << 20) return '${(bytes / (1 << 10)).toStringAsFixed(1)} KB';
  if (bytes < 1 << 30) return '${(bytes / (1 << 20)).toStringAsFixed(1)} MB';
  if (bytes < 1 << 40) return '${(bytes / (1 << 30)).toStringAsFixed(gbDecimals)} GB';
  return '${(bytes / (1 << 40)).toStringAsFixed(2)} TB';
}
