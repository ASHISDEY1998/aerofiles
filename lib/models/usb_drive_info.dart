class UsbDriveInfo {
  final String path;
  final String name;
  final String uuid;
  final bool isRemovable;
  final int totalBytes;
  final int freeBytes;
  final int usedBytes;

  const UsbDriveInfo({
    required this.path,
    required this.name,
    required this.uuid,
    required this.isRemovable,
    required this.totalBytes,
    required this.freeBytes,
    required this.usedBytes,
  });

  factory UsbDriveInfo.fromMap(Map<String, dynamic> map) {
    return UsbDriveInfo(
      path: map['path'] as String? ?? '',
      name: map['name'] as String? ?? 'USB Drive',
      uuid: map['uuid'] as String? ?? '',
      isRemovable: map['isRemovable'] as bool? ?? true,
      totalBytes: (map['totalBytes'] as num?)?.toInt() ?? 0,
      freeBytes: (map['freeBytes'] as num?)?.toInt() ?? 0,
      usedBytes: (map['usedBytes'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toMap() => {
    'path': path,
    'name': name,
    'uuid': uuid,
    'isRemovable': isRemovable,
    'totalBytes': totalBytes,
    'freeBytes': freeBytes,
    'usedBytes': usedBytes,
  };

  String get formattedTotal => _formatBytes(totalBytes);
  String get formattedFree => _formatBytes(freeBytes);
  String get formattedUsed => _formatBytes(usedBytes);

  String get subtitle {
    if (totalBytes > 0) {
      return '$formattedFree free of $formattedTotal • External USB Storage';
    }
    return 'External USB Storage • Tap to browse';
  }

  static String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    const suffixes = ['B', 'KB', 'MB', 'GB', 'TB'];
    var i = (bytes > 0) ? (bytes.toString().length - 1) ~/ 3 : 0;
    if (i >= suffixes.length) i = suffixes.length - 1;
    final value = bytes / (1 << (i * 10));
    return '${value.toStringAsFixed(1)} ${suffixes[i]}';
  }
}
