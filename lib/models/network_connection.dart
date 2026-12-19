import 'package:flutter/foundation.dart';

enum ProtocolType {
  smb,
  webdav,
  ftp,
  sftp,
  gdrive,
  onedrive,
  dropbox,
}

class NetworkConnection {
  final String id;
  final String name;
  final ProtocolType protocol;
  final String host;
  final int port;
  final String path;
  final String username;
  final String password;
  final bool isAnonymous;
  final DateTime lastConnected;

  /// WebDAV only. Null for connections saved before it could be chosen.
  final bool? https;

  /// SHA-256 of certificates the user accepted although Android cannot verify them.
  final List<String> trustedCertificates;

  /// Where the server is away from home, e.g. its Tailscale address. Empty if it has none.
  final String remoteHost;

  /// The home address while [host] is [remoteHost]. Never saved: saving keeps the home address.
  final String? homeHost;

  bool get hasRemote => remoteHost.isNotEmpty && remoteHost != (homeHost ?? host);

  /// True if this copy goes through the remote address.
  bool get isRemoteRoute => homeHost != null;

  @visibleForTesting
  NetworkConnection get copyWithoutRemote => NetworkConnection.fromJson({...toJson(), 'remoteHost': host});

  /// The same server, reached through [remoteHost].
  NetworkConnection get viaRemote => isRemoteRoute ? this : _copy(host: remoteHost, homeHost: host);

  bool get usesHttps => https ?? port == 443;

  const NetworkConnection({
    required this.id,
    required this.name,
    required this.protocol,
    required this.host,
    required this.port,
    this.path = '/',
    this.username = '',
    this.password = '',
    this.isAnonymous = false,
    required this.lastConnected,
    this.https,
    this.trustedCertificates = const [],
    this.remoteHost = '',
    this.homeHost,
  });

  NetworkConnection trusting(List<String> certificates) => _copy(trustedCertificates: certificates);

  NetworkConnection _copy({String? host, String? homeHost, List<String>? trustedCertificates}) => NetworkConnection(
        id: id,
        name: name,
        protocol: protocol,
        host: host ?? this.host,
        port: port,
        path: path,
        username: username,
        password: password,
        isAnonymous: isAnonymous,
        lastConnected: lastConnected,
        https: https,
        trustedCertificates: trustedCertificates ?? this.trustedCertificates,
        remoteHost: remoteHost,
        homeHost: homeHost ?? this.homeHost,
      );

  String get protocolName {
    switch (protocol) {
      case ProtocolType.smb:
        return 'SMB / Windows Share';
      case ProtocolType.webdav:
        return 'WebDAV';
      case ProtocolType.ftp:
        return 'FTP';
      case ProtocolType.sftp:
        return 'SFTP (SSH)';
      case ProtocolType.gdrive:
        return 'Google Drive';
      case ProtocolType.onedrive:
        return 'OneDrive';
      case ProtocolType.dropbox:
        return 'Dropbox';
    }
  }

  static int defaultPortFor(ProtocolType protocol) {
    switch (protocol) {
      case ProtocolType.smb:
        return 445;
      case ProtocolType.webdav:
        return 443;
      case ProtocolType.ftp:
        return 21;
      case ProtocolType.sftp:
        return 22;
      default:
        return 80;
    }
  }

  String get cleanSharePath {
    var p = path.trim();
    while (p.startsWith('/')) {
      p = p.substring(1);
    }
    while (p.endsWith('/')) {
      p = p.substring(0, p.length - 1);
    }
    return p;
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'protocol': protocol.index,
      'host': homeHost ?? host,
      'port': port,
      'path': path,
      'username': username,
      'password': password,
      'isAnonymous': isAnonymous,
      'lastConnected': lastConnected.toIso8601String(),
      'https': ?https,
      if (trustedCertificates.isNotEmpty) 'trustedCertificates': trustedCertificates,
      if (remoteHost.isNotEmpty) 'remoteHost': remoteHost,
    };
  }

  factory NetworkConnection.fromJson(Map<String, dynamic> json) {
    return NetworkConnection(
      id: json['id'] as String,
      name: json['name'] as String,
      protocol: ProtocolType.values[json['protocol'] as int],
      host: json['host'] as String,
      port: json['port'] as int,
      path: json['path'] as String? ?? '/',
      username: json['username'] as String? ?? '',
      password: json['password'] as String? ?? '',
      isAnonymous: json['isAnonymous'] as bool? ?? false,
      lastConnected: DateTime.parse(json['lastConnected'] as String),
      https: json['https'] as bool?,
      trustedCertificates: (json['trustedCertificates'] as List?)?.cast<String>() ?? const [],
      remoteHost: json['remoteHost'] as String? ?? '',
    );
  }
}
