import 'dart:io';

import 'package:dart_smb2/dart_smb2.dart';
import 'package:dartssh2/dartssh2.dart';

/// Why a folder could not be opened, in words for the user.
class FolderException implements Exception {
  const FolderException(this.message);

  final String message;

  /// [error] is whatever the server library threw while listing a folder of [server].
  factory FolderException.from(Object error, String server) {
    if (error is FolderException) return error;
    const noAccess = 'You have no permission to open this folder.';
    const missing = 'This folder no longer exists.';
    final noAnswer = '$server did not answer. Check that it is on and that you are on the same network.';

    final status = httpStatus(error);
    if (status == 401 || error is SSHAuthError) {
      return FolderException('$server did not accept the username or password.');
    }
    if (status == 403) return const FolderException(noAccess);
    if (status == 404) return const FolderException(missing);
    if (status != null) return FolderException('$server answered with error $status.');

    if (error is SftpStatusError) {
      if (error.code == SftpStatusCode.permissionDenied) return const FolderException(noAccess);
      if (error.code == SftpStatusCode.noSuchFile) return const FolderException(missing);
      return FolderException('$server could not open this folder: ${error.message}');
    }
    if (error is Smb2Exception && !error.isConnectionError) {
      return FolderException('$server could not open this folder: ${error.message}');
    }
    if (error is FileSystemException) {
      return FolderException(error.osError?.errorCode == 2 ? missing : noAccess);
    }
    if (_isTlsError(error)) {
      return FolderException(
        '$server has no secure connection this phone trusts. Open it from the Network tab to check its '
        'certificate, or turn off HTTPS there if the server does not use it.',
      );
    }
    return FolderException(noAnswer);
  }

  static bool _isTlsError(Object error) {
    if (error is TlsException) return true;
    try {
      return (error as dynamic).error is TlsException; // Inside a DioException
    } catch (_) {
      return false;
    }
  }

  /// Status code of a failed WebDAV request (a DioException, from a package we do not depend on).
  static int? httpStatus(Object error) {
    try {
      return (error as dynamic).response?.statusCode as int?;
    } catch (_) {
      return null;
    }
  }

  @override
  String toString() => message;
}
