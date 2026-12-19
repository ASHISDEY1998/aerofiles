import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../models/network_connection.dart';
import '../../services/network/trusted_certificates.dart';
import '../../services/network/aerolink_service.dart';
import '../../services/network/lan_scanner_service.dart';
import '../../services/network/server_route.dart';
import '../../services/file_operation_service.dart';
import '../../services/quick_access_service.dart';
import '../../services/settings_service.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/sftp_vfs.dart';
import '../../services/vfs/smb_vfs.dart';
import '../../services/vfs/webdav_vfs.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/apple_card.dart';
import '../../widgets/settings_nav_button.dart';
import '../local/directory_browser_screen.dart';
import '../../widgets/aero_dialog.dart';
import 'aerolink_mesh_view.dart';

class NetworkTab extends StatefulWidget {
  /// A saved server to open, by id: set by a favorite or a home screen widget.
  static final ValueNotifier<String?> openRequest = ValueNotifier(null);

  final LocalVfs localVfs;
  final bool isActive;
  final Duration pingInterval;

  @visibleForTesting
  final Future<int?> Function(String host, int port)? probeHost;

  const NetworkTab({
    super.key,
    required this.localVfs,
    this.isActive = true,
    this.pingInterval = const Duration(seconds: 3),
    this.probeHost,
  });

  /// Opens the Apple-standard network connection modal sheet.
  static Future<NetworkConnection?> showNetworkConnectionSheet(
    BuildContext context, {
    String? prefilledHost,
    int? prefilledPort,
    ProtocolType? prefilledProtocol,
    String? prefilledName,
    NetworkConnection? existing,
  }) {
    return showCupertinoModalPopup<NetworkConnection>(
      context: context,
      builder: (ctx) => _NetworkConnectionSheet(
        prefilledHost: prefilledHost,
        prefilledPort: prefilledPort,
        prefilledProtocol: prefilledProtocol,
        prefilledName: prefilledName,
        existing: existing,
      ),
    );
  }

  @override
  State<NetworkTab> createState() => _NetworkTabState();
}

class _NetworkTabState extends State<NetworkTab> with WidgetsBindingObserver {
  final _lanScanner = LanScannerService();

  bool _isScanning = false;
  double _scanProgress = 0.0;
  List<DiscoveredDevice> _discoveredDevices = [];

  // Live Connection Status Tracking
  final Map<String, bool?> _connectionStatus = {};
  final Map<String, int?> _pingLatencies = {};

  /// Servers that answer at their remote address, not at home.
  final Map<String, bool> _viaRemote = {};
  bool _isPingingAll = false;
  bool _isResumed = true;
  Timer? _statusTimer;

  List<NetworkConnection> get _savedConnections => SettingsService.instance.savedConnections;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.isActive) {
      _startLiveMonitoring();
    }
    NetworkTab.openRequest.addListener(_openRequested);
    WidgetsBinding.instance.addPostFrameCallback((_) => _openRequested());
  }

  void _openRequested() {
    final id = NetworkTab.openRequest.value;
    if (id == null || !mounted) return;
    NetworkTab.openRequest.value = null;
    final conn = SettingsService.instance.savedConnections.where((c) => c.id == id).firstOrNull;
    if (conn == null) {
      AeroToast.show(context, message: 'That server was removed', tone: AeroToastTone.warning);
      QuickAccessService.instance.syncServer(id);
      return;
    }
    _openRemoteConnection(conn);
  }

  @override
  void didUpdateWidget(covariant NetworkTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isActive != widget.isActive) {
      if (widget.isActive && _isResumed) {
        _startLiveMonitoring();
        AeroLinkService.instance.broadcastDiscoveryQuery();
      } else if (!widget.isActive) {
        _stopLiveMonitoring();
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _isResumed = state == AppLifecycleState.resumed;
    if (_isResumed && widget.isActive) {
      _startLiveMonitoring();
      AeroLinkService.instance.broadcastDiscoveryQuery();
    } else if (!_isResumed) {
      _stopLiveMonitoring();
    }
  }

  @override
  void dispose() {
    NetworkTab.openRequest.removeListener(_openRequested);
    _stopLiveMonitoring();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _startLiveMonitoring() {
    _pingAllConnections();
    _statusTimer?.cancel();
    _statusTimer = Timer.periodic(widget.pingInterval, (_) {
      if (!mounted || !widget.isActive || !_isResumed) return;
      _pingAllConnections();
    });
  }

  void _stopLiveMonitoring() {
    _statusTimer?.cancel();
    _statusTimer = null;
  }

  Future<void> _pingAllConnections() async {
    if (_isPingingAll) return;
    _isPingingAll = true;
    try {
      final conns = List<NetworkConnection>.from(_savedConnections);
      final validIds = conns.map((c) => c.id).toSet();
      _connectionStatus.removeWhere((id, _) => !validIds.contains(id));
      _pingLatencies.removeWhere((id, _) => !validIds.contains(id));

      if (conns.isEmpty) return;
      final probe = widget.probeHost ??
          (String host, int port) => LanScannerService.pingHost(host, port, timeoutMs: 1000);

      // Probe all servers in parallel without clearing known state so status flips smoothly.
      await Future.wait(
        conns.map((conn) async {
          var latency = await probe(conn.host, conn.port);
          var remote = false;
          if (latency == null && conn.hasRemote) {
            latency = await probe(conn.remoteHost, conn.port);
            remote = latency != null;
          }
          if (!mounted) return;
          final online = latency != null;
          if (_viaRemote[conn.id] != remote) setState(() => _viaRemote[conn.id] = remote);
          final prevStatus = _connectionStatus[conn.id];
          final prevLatency = _pingLatencies[conn.id];
          if (prevStatus != online || prevLatency != latency) {
            setState(() {
              _connectionStatus[conn.id] = online;
              _pingLatencies[conn.id] = latency;
            });
          }
        }),
      );
    } finally {
      _isPingingAll = false;
    }
  }

  void _startLanScan() async {
    setState(() {
      _isScanning = true;
      _scanProgress = 0.0;
      _discoveredDevices = [];
    });

    final devices = await _lanScanner.scanLocalNetwork(
      onProgress: (p) {
        if (mounted) setState(() => _scanProgress = p);
      },
    );

    if (mounted) {
      setState(() {
        _discoveredDevices = devices;
        _isScanning = false;
      });
    }
  }

  void _showConnectionOptions(NetworkConnection conn) {
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: Text(conn.name),
        message: Text('${conn.protocolName} • ${conn.host}:${conn.port}'),
        actions: [
          AeroSheetAction(
            icon: CupertinoIcons.link,
            label: 'Connect to Server',
            onPressed: () {
              Navigator.pop(ctx);
              _openRemoteConnection(conn);
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.pencil,
            label: 'Edit Credentials & Drive',
            onPressed: () {
              Navigator.pop(ctx);
              _showAddConnectionDialog(existing: conn);
            },
          ),
          AeroSheetAction(
            icon: QuickAccessService.instance.isFavorite(FavoriteKind.server, conn.id)
                ? CupertinoIcons.star_slash
                : CupertinoIcons.star,
            label: QuickAccessService.instance.isFavorite(FavoriteKind.server, conn.id)
                ? 'Remove from Favorites'
                : 'Add to Favorites',
            onPressed: () {
              Navigator.pop(ctx);
              QuickAccessService.instance
                  .toggleFavorite(Favorite(kind: FavoriteKind.server, target: conn.id, name: conn.name));
            },
          ),
          AeroSheetAction(
            icon: CupertinoIcons.trash,
            label: 'Remove Connection',
            isDestructiveAction: true,
            onPressed: () async {
              Navigator.pop(ctx);
              await SettingsService.instance.removeConnection(conn.id);
              await QuickAccessService.instance.syncServer(conn.id);
              _connectionStatus.remove(conn.id);
              _pingLatencies.remove(conn.id);
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    );
  }

  void _openRemoteConnection(NetworkConnection conn) async {
    // If credentials are empty and not marked anonymous, ask user
    if (!conn.isAnonymous && conn.username.isEmpty) {
      _showAddConnectionDialog(existing: conn);
      return;
    }

    if (conn.hasRemote) {
      final routed = await _findRoute(conn);
      if (routed == null || !mounted) return;
      conn = routed;
    }

    if (conn.protocol == ProtocolType.smb) {
      showCupertinoDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => const Center(
          child: CupertinoActivityIndicator(radius: 16),
        ),
      );

      final smbVfs = SmbVfs(conn);
      try {
        await smbVfs.connect();
        if (!mounted) return;
        Navigator.pop(context); // Dismiss loading
        Navigator.push(
          context,
          CupertinoPageRoute(
            builder: (_) => DirectoryBrowserScreen(
              vfs: smbVfs,
              initialPath: '',
              title: conn.name,
            ),
          ),
        ).then((_) {
          ServerRoute.release();
          if (mounted && widget.isActive) _pingAllConnections();
        });
      } catch (e) {
        if (!mounted) return;
        Navigator.pop(context); // Dismiss loading
        setState(() {
          _connectionStatus[conn.id] = false;
          _pingLatencies[conn.id] = null;
        });
        showCupertinoDialog(
          context: context,
          builder: (ctx) => AeroDialog(
            title: const Text('Connection Failed'),
            content: Text('Could not connect to ${conn.host}: ${e.toString()}'),
            actions: [
              AeroDialogAction(
                child: const Text('Edit Credentials'),
                onPressed: () {
                  Navigator.pop(ctx);
                  _showAddConnectionDialog(existing: conn);
                },
              ),
              AeroDialogAction(
                isDefaultAction: true,
                child: const Text('OK'),
                onPressed: () => Navigator.pop(ctx),
              ),
            ],
          ),
        );
      }
    } else if (conn.protocol == ProtocolType.webdav) {
      await _openWebDav(conn);
    } else if (conn.protocol == ProtocolType.sftp) {
      final checked = await _checkHostKey(conn);
      if (checked == null || !mounted) return;
      final vfs = SftpVfs(checked);
      Navigator.push(
        context,
        CupertinoPageRoute(
          builder: (_) => DirectoryBrowserScreen(
            vfs: vfs,
            initialPath: '/',
            title: conn.name,
          ),
        ),
      ).then((_) {
        ServerRoute.release();
        if (mounted && widget.isActive) _pingAllConnections();
      });
    } else {
      AeroToast.show(
        context,
        message: "${conn.protocolName} servers can't be opened yet. Use SMB, WebDAV or SFTP.",
        tone: AeroToastTone.warning,
      );
    }
  }

  Future<void> _openWebDav(NetworkConnection conn) async {
    if (conn.usesHttps) {
      final checked = await _checkCertificate(conn);
      if (checked == null || !mounted) return;
      conn = checked;
    }
    await Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => DirectoryBrowserScreen(
          vfs: WebDavVfs(conn),
          initialPath: '/',
          title: conn.name,
        ),
      ),
    );
    ServerRoute.release();
    if (mounted && widget.isActive) _pingAllConnections();
  }

  /// The way to [conn]: at home, or through Tailscale, which is switched on for it. Null if
  /// neither works; the user was told why.
  Future<NetworkConnection?> _findRoute(NetworkConnection conn) async {
    final status = ValueNotifier('Looking for ${conn.name}…');
    showCupertinoDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => Center(
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 48),
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
          decoration: BoxDecoration(
            color: AppleColors.darkElevated,
            borderRadius: BorderRadius.circular(kAeroPopupRadius),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const CupertinoActivityIndicator(radius: 14),
                const SizedBox(height: 14),
                ValueListenableBuilder<String>(
                  valueListenable: status,
                  builder: (_, text, _) => Text(
                    text,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppleColors.textPrimary, fontSize: 14.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final RouteResult result;
    try {
      result = await ServerRoute.reach(conn, onStatus: (text) => status.value = text);
    } finally {
      if (mounted) Navigator.pop(context);
    }
    if (!mounted) return null;
    if (result.connection != null) {
      if (result.connection!.isRemoteRoute) {
        AeroToast.show(context, message: 'Connected through Tailscale', tone: AeroToastTone.success);
      }
      return result.connection;
    }

    final noTailscale = result.problem == RouteProblem.noTailscale;
    await showCupertinoDialog<void>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text(noTailscale ? 'Tailscale Is Needed' : "Can't Reach ${conn.name}"),
        content: Text(
          noTailscale
              ? '${conn.name} is not on this network. Install Tailscale and sign in once, then AeroFiles '
                  'switches it on whenever you open the server away from home.'
              : '${conn.host} did not answer here, and ${conn.remoteHost} did not answer through Tailscale. '
                  'Check that Tailscale is signed in, and that the server is on.',
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(ctx), child: const Text('Close')),
          AeroDialogAction(
            isDefaultAction: true,
            onPressed: () {
              Navigator.pop(ctx);
              FileOperationService.instance.openUrl(
                context,
                noTailscale
                    ? 'https://play.google.com/store/apps/details?id=com.tailscale.ipn'
                    : 'https://login.tailscale.com/admin/machines',
              );
            },
            child: Text(noTailscale ? 'Get Tailscale' : 'Tailscale Devices'),
          ),
        ],
      ),
    );
    ServerRoute.release();
    return null;
  }

  /// Asks before a certificate is used that Android cannot verify. Null if the user declined.
  Future<NetworkConnection?> _checkCertificate(NetworkConnection conn) async {
    final unknown = await _whileWaiting(() => TrustedCertificates.untrusted(conn.host, conn.port));
    if (!mounted) return null;
    // Null: opening the folder fails as well, and shows the reason
    if (unknown == null || unknown.every(conn.trustedCertificates.contains)) return conn;
    final code = unknown.last.substring(0, 32).toUpperCase().replaceAllMapped(RegExp('.{4}'), (m) => '${m[0]} ').trim();
    return _askToTrust(conn, unknown, code: 'SHA-256 starts with\n$code', ssh: false);
  }

  /// Asks before an SFTP server is used whose key is not the one accepted before. Null if the user
  /// declined.
  Future<NetworkConnection?> _checkHostKey(NetworkConnection conn) async {
    final key = await _whileWaiting(() => SftpVfs.hostKeyOf(conn.host, conn.port));
    if (!mounted) return null;
    if (key == null || conn.trustedCertificates.contains(key)) return conn;
    return _askToTrust(conn, [key], code: 'Key fingerprint\n$key', ssh: true);
  }

  Future<T?> _whileWaiting<T>(Future<T> Function() work) async {
    showCupertinoDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const Center(child: CupertinoActivityIndicator(radius: 16)),
    );
    try {
      return await work();
    } catch (_) {
      return null;
    } finally {
      if (mounted) Navigator.pop(context);
    }
  }

  Future<NetworkConnection?> _askToTrust(
    NetworkConnection conn,
    List<String> ids, {
    required String code,
    required bool ssh,
  }) async {
    final changed = conn.trustedCertificates.isNotEmpty;
    final what = ssh ? 'key' : 'certificate';
    final trusted = await showCupertinoDialog<bool>(
      context: context,
      builder: (ctx) => AeroDialog(
        title: Text(changed ? 'The Server ${ssh ? 'Key' : 'Certificate'} Has Changed' : 'Trust This Server?'),
        content: Text(
          '${changed ? '"${conn.name}" now shows a different $what than the one you accepted. This happens when '
                  'it is ${ssh ? 'reinstalled' : 'renewed'}, but also if another device pretends to be your server.' : ssh ? 'This is the first time this phone connects to "${conn.name}". Check that the key matches the one '
                  'of your server, or only continue on a network you trust.' : 'This phone cannot verify the certificate of "${conn.name}". That is normal for a NAS at home. '
                  'Only continue on a network you trust.'}'
          '\n\n$code',
        ),
        actions: [
          AeroDialogAction(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          AeroDialogAction(
            isDestructiveAction: changed,
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Trust'),
          ),
        ],
      ),
    );
    if (trusted != true) return null;
    final updated = conn.trusting(ids);
    await SettingsService.instance.saveConnection(updated);
    return updated;
  }

  void _showAddConnectionDialog({
    String? prefilledHost,
    int? prefilledPort,
    ProtocolType? prefilledProtocol,
    String? prefilledName,
    NetworkConnection? existing,
  }) {
    NetworkTab.showNetworkConnectionSheet(
      context,
      prefilledHost: prefilledHost,
      prefilledPort: prefilledPort,
      prefilledProtocol: prefilledProtocol,
      prefilledName: prefilledName,
      existing: existing,
    ).then((conn) async {
      if (conn == null) return;
      await SettingsService.instance.saveConnection(conn);
      await QuickAccessService.instance.syncServer(conn.id, name: conn.name);
      if (mounted) {
        setState(() {});
        _pingAllConnections();
        _openRemoteConnection(conn);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      body: CustomScrollView(
        slivers: [
          TabSliverAppBar(
            title: 'Network',
            showBottomBorder: true,
            onSettingsReturned: () {
              if (mounted) setState(() {});
            },
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 28),
            sliver: SliverList(
              delegate: SliverChildListDelegate([
                // AeroLink Mesh - Private Device-to-Device Sharing & Zero-Download Streaming
                AeroLinkMeshView(localVfs: widget.localVfs),

                const SizedBox(height: 24),

                // Network Storage Header + Add & Refresh Buttons
                Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Network Storage & Servers',
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: AppleColors.textSecondary,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Row(
                      children: [
                        CupertinoButton(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          minimumSize: Size.zero,
                          borderRadius: BorderRadius.circular(10),
                          color: AppleColors.systemBlue.withValues(alpha: 0.12),
                          onPressed: _isScanning ? null : _startLanScan,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (_isScanning)
                                const CupertinoActivityIndicator(radius: 6)
                              else
                                const Icon(CupertinoIcons.arrow_clockwise, size: 12, color: AppleColors.systemBlue),
                              const SizedBox(width: 4),
                              Text(
                                _isScanning ? '${(_scanProgress * 100).toInt()}%' : 'Scan LAN',
                                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppleColors.systemBlue),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        CupertinoButton(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          minimumSize: Size.zero,
                          borderRadius: BorderRadius.circular(10),
                          color: AppleColors.systemBlue.withValues(alpha: 0.12),
                          onPressed: () => _showAddConnectionDialog(),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.plus, size: 12, color: AppleColors.systemBlue),
                              SizedBox(width: 4),
                              Text('Add', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: AppleColors.systemBlue)),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ],
                ),

                if (_isScanning) ...[
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: _scanProgress,
                      backgroundColor: AppleColors.darkElevated,
                      valueColor: const AlwaysStoppedAnimation(AppleColors.systemBlue),
                    ),
                  ),
                ],

                const SizedBox(height: 10),

                // Saved Network Locations
                ..._savedConnections.map((conn) {
                  final status = _connectionStatus[conn.id];
                  final latency = _pingLatencies[conn.id];

                  return Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: AppleCard(
                      onTap: () => _openRemoteConnection(conn),
                      onLongPress: () => _showConnectionOptions(conn),
                      padding: const EdgeInsets.all(16),
                      child: Row(
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Container(
                                width: 44,
                                height: 44,
                                decoration: BoxDecoration(
                                  color: AppleColors.systemBlue.withValues(alpha: 0.15),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                alignment: Alignment.center,
                                child: Icon(
                                  conn.protocol == ProtocolType.sftp
                                      ? Icons.terminal_rounded
                                      : conn.protocol == ProtocolType.webdav
                                          ? CupertinoIcons.cloud_fill
                                          : conn.protocol == ProtocolType.ftp
                                              ? CupertinoIcons.folder_fill_badge_person_crop
                                              : CupertinoIcons.archivebox_fill,
                                  color: AppleColors.systemBlue,
                                  size: 24,
                                ),
                              ),
                              // Live status dot
                              Positioned(
                                right: -2,
                                bottom: -2,
                                child: Container(
                                  width: 12,
                                  height: 12,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: status == true
                                        ? AppleColors.systemGreen
                                        : status == false
                                            ? Colors.white24
                                            : AppleColors.systemBlueSubtle,
                                    border: Border.all(color: Colors.black, width: 2),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Flexible(
                                      child: Text(
                                        conn.name,
                                        style: const TextStyle(
                                          color: AppleColors.textPrimary,
                                          fontSize: 16,
                                          fontWeight: FontWeight.w600,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    if (status == true && latency != null)
                                      Container(
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                        decoration: BoxDecoration(
                                          color: AppleColors.systemGreen.withValues(alpha: 0.15),
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          '${latency}ms',
                                          style: const TextStyle(
                                            color: AppleColors.systemGreen,
                                            fontSize: 10,
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                                const SizedBox(height: 2),
                                Row(
                                  children: [
                                    Text(
                                      status == true
                                          ? (_viaRemote[conn.id] == true ? 'Online via Tailscale • ' : 'Online • ')
                                          : status == false
                                              ? (conn.hasRemote ? 'Away • tap to connect • ' : 'Offline • ')
                                              : 'Checking • ',
                                      style: TextStyle(
                                        color: status == true
                                            ? AppleColors.systemGreen
                                            : AppleColors.textTertiary,
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        '${conn.protocolName} • ${_viaRemote[conn.id] == true ? conn.remoteHost : conn.host}:${conn.port}${conn.cleanSharePath.isNotEmpty ? '/${conn.cleanSharePath}' : ''}',
                                        style: const TextStyle(color: AppleColors.textSecondary, fontSize: 12),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            icon: const Icon(CupertinoIcons.ellipsis_circle, color: AppleColors.textSecondary, size: 22),
                            tooltip: 'Connection options',
                            onPressed: () => _showConnectionOptions(conn),
                          ),
                          const Icon(CupertinoIcons.chevron_right, size: 16, color: AppleColors.textTertiary),
                        ],
                      ),
                    ),
                  );
                }),

                if (_savedConnections.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: AppleCard(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
                      child: Row(
                        children: [
                          Icon(CupertinoIcons.antenna_radiowaves_left_right, color: AppleColors.textSecondary.withValues(alpha: 0.6), size: 28),
                          const SizedBox(width: 14),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('No Saved Servers', style: TextStyle(color: AppleColors.textPrimary, fontWeight: FontWeight.w600, fontSize: 15)),
                                SizedBox(height: 2),
                                Text('Tap "+ Add" to connect an SMB, SFTP, or WebDAV drive.', style: TextStyle(color: AppleColors.textSecondary, fontSize: 12)),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                if (_discoveredDevices.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'Discovered on Local Network (${_discoveredDevices.length})',
                        style: const TextStyle(color: AppleColors.textSecondary, fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ..._discoveredDevices.map((dev) {
                    final isSmb = dev.serviceType.contains('SMB');
                    final isSftp = dev.serviceType.contains('SFTP');
                    final isWeb = dev.serviceType.contains('WebDAV') || dev.serviceType.contains('HTTP');

                    final icon = isSmb
                        ? CupertinoIcons.desktopcomputer
                        : isSftp
                            ? Icons.terminal_rounded
                            : isWeb
                                ? CupertinoIcons.cloud_fill
                                : CupertinoIcons.folder_fill_badge_person_crop;

                    final color = isSmb
                        ? AppleColors.systemBlue
                        : isSftp
                            ? AppleColors.systemPurple
                            : isWeb
                                ? AppleColors.systemOrange
                                : AppleColors.systemGreen;

                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: AppleColors.darkElevated,
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: Colors.white12, width: 0.5),
                        ),
                        child: Row(
                          children: [
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: color.withValues(alpha: 0.15),
                                borderRadius: BorderRadius.circular(10),
                              ),
                              alignment: Alignment.center,
                              child: Icon(icon, color: color, size: 20),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    dev.hostname,
                                    style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 2),
                                  Row(
                                    children: [
                                      Text(
                                        '${dev.serviceType} • ${dev.ip}:${dev.port}',
                                        style: const TextStyle(color: AppleColors.textSecondary, fontSize: 11),
                                      ),
                                      if (dev.pingMs != null) ...[
                                        const SizedBox(width: 6),
                                        Text(
                                          '(${dev.pingMs}ms)',
                                          style: const TextStyle(color: AppleColors.systemGreen, fontSize: 11),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                              color: AppleColors.systemBlueSubtle,
                              borderRadius: BorderRadius.circular(12),
                              child: const Text(
                                'Connect',
                                style: TextStyle(color: AppleColors.systemBlue, fontSize: 13, fontWeight: FontWeight.bold),
                              ),
                              onPressed: () {
                                _showAddConnectionDialog(
                                  prefilledHost: dev.ip,
                                  prefilledPort: dev.port,
                                  prefilledProtocol: isSftp
                                      ? ProtocolType.sftp
                                      : isWeb
                                          ? ProtocolType.webdav
                                          : ProtocolType.smb,
                                  prefilledName: dev.hostname,
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
                const SizedBox(height: 24),
              ]),
            ),
          ),
        ],
      ),
    );
  }
}

class _NetworkConnectionSheet extends StatefulWidget {
  final String? prefilledHost;
  final int? prefilledPort;
  final ProtocolType? prefilledProtocol;
  final String? prefilledName;
  final NetworkConnection? existing;

  const _NetworkConnectionSheet({
    this.prefilledHost,
    this.prefilledPort,
    this.prefilledProtocol,
    this.prefilledName,
    this.existing,
  });

  @override
  State<_NetworkConnectionSheet> createState() => _NetworkConnectionSheetState();
}

class _NetworkConnectionSheetState extends State<_NetworkConnectionSheet> {
  late final TextEditingController _nameController;
  late final TextEditingController _hostController;
  late final TextEditingController _remoteController;
  late final TextEditingController _portController;
  late final TextEditingController _shareController;
  late final TextEditingController _userController;
  late final TextEditingController _passController;

  late ProtocolType _selectedProtocol;
  late bool _isAnonymous;
  late bool _useHttps;

  static const _httpsPorts = {443, 5006};
  bool _obscurePassword = true;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    _selectedProtocol = widget.existing?.protocol ?? widget.prefilledProtocol ?? ProtocolType.smb;
    _isAnonymous = widget.existing?.isAnonymous ?? false;
    _nameController = TextEditingController(text: widget.existing?.name ?? widget.prefilledName ?? '');
    _hostController = TextEditingController(text: widget.existing?.host ?? widget.prefilledHost ?? '');
    _remoteController = TextEditingController(text: widget.existing?.remoteHost ?? '');
    _portController = TextEditingController(
      text: (widget.existing?.port ?? widget.prefilledPort ?? NetworkConnection.defaultPortFor(_selectedProtocol))
          .toString(),
    );
    _useHttps = widget.existing?.usesHttps ?? _httpsPorts.contains(int.tryParse(_portController.text));
    _shareController = TextEditingController(
      text: widget.existing?.path.isNotEmpty == true ? widget.existing!.path : '',
    );
    _userController = TextEditingController(text: widget.existing?.username ?? '');
    _passController = TextEditingController(text: widget.existing?.password ?? '');
  }

  @override
  void dispose() {
    _nameController.dispose();
    _hostController.dispose();
    _remoteController.dispose();
    _portController.dispose();
    _shareController.dispose();
    _userController.dispose();
    _passController.dispose();
    super.dispose();
  }

  String _protocolSubtitle(ProtocolType protocol) {
    switch (protocol) {
      case ProtocolType.smb:
        return 'Windows / Samba / ZimaOS / NAS share';
      case ProtocolType.webdav:
        return 'HTTP / HTTPS WebDAV server';
      case ProtocolType.sftp:
        return 'Encrypted SSH File Transfer';
      case ProtocolType.ftp:
        return 'Standard FTP server';
      case ProtocolType.gdrive:
        return 'Google Drive cloud storage';
      case ProtocolType.onedrive:
        return 'OneDrive cloud storage';
      case ProtocolType.dropbox:
        return 'Dropbox cloud storage';
    }
  }

  /// Switches between the usual port pairs, and leaves any other port alone.
  void _setHttps(bool value) {
    const pairs = {80: 443, 5005: 5006};
    final port = int.tryParse(_portController.text.trim());
    final other = value
        ? pairs[port]
        : pairs.entries.where((e) => e.value == port).firstOrNull?.key;
    setState(() {
      _useHttps = value;
      if (other != null) _portController.text = '$other';
    });
  }

  void _submit() {
    final host = _hostController.text.trim();
    if (host.isEmpty) {
      setState(() => _validationError = 'Enter a server IP address or hostname.');
      return;
    }
    final port = int.tryParse(_portController.text.trim()) ?? NetworkConnection.defaultPortFor(_selectedProtocol);
    final existing = widget.existing;
    final sameServer = existing != null && existing.host == host && existing.port == port;
    final conn = NetworkConnection(
      id: widget.existing?.id ?? DateTime.now().millisecondsSinceEpoch.toString(),
      name: _nameController.text.trim().isNotEmpty ? _nameController.text.trim() : host,
      protocol: _selectedProtocol,
      host: host,
      port: port,
      path: _shareController.text.trim(),
      username: _isAnonymous ? '' : _userController.text.trim(),
      password: _isAnonymous ? '' : _passController.text.trim(),
      isAnonymous: _isAnonymous,
      lastConnected: DateTime.now(),
      https: _selectedProtocol == ProtocolType.webdav ? _useHttps : null,
      trustedCertificates: sameServer ? existing.trustedCertificates : const [],
      remoteHost: _remoteController.text.trim(),
    );
    Navigator.pop(context, conn);
  }

  Widget _buildInputField({
    required TextEditingController controller,
    required String placeholder,
    IconData? prefixIcon,
    required bool isDark,
    bool obscureText = false,
    bool autocorrect = true,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
    TextInputAction textInputAction = TextInputAction.next,
    TextAlign textAlign = TextAlign.start,
    Widget? suffix,
    ValueChanged<String>? onChanged,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF141416) : AppleColors.lightBackground,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
          width: 0.7,
        ),
      ),
      child: CupertinoTextField(
        controller: controller,
        placeholder: placeholder,
        obscureText: obscureText,
        autocorrect: autocorrect,
        enableSuggestions: autocorrect,
        keyboardType: keyboardType,
        inputFormatters: inputFormatters,
        textInputAction: textInputAction,
        textAlign: textAlign,
        onChanged: onChanged,
        padding: EdgeInsets.symmetric(
          horizontal: prefixIcon != null ? 10 : 12,
          vertical: 13,
        ),
        decoration: null,
        style: TextStyle(
          color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
          fontSize: 15,
        ),
        placeholderStyle: TextStyle(
          color: isDark ? AppleColors.textTertiary : AppleColors.textSecondaryLight,
          fontSize: 14,
        ),
        prefix: prefixIcon != null
            ? Padding(
                padding: const EdgeInsets.only(left: 12, right: 4),
                child: Icon(
                  prefixIcon,
                  size: 17,
                  color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                ),
              )
            : null,
        suffix: suffix,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final viewInsetsBottom = MediaQuery.of(context).viewInsets.bottom;
    final sheetBg = isDark ? AppleColors.darkCard : AppleColors.lightBackground;
    final cardBg = isDark ? AppleColors.darkElevated : AppleColors.lightCard;
    final borderCol = isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke;
    final primaryText = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final secondaryText = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;

    return Material(
      color: Colors.transparent,
      child: Container(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.90,
        ),
        decoration: BoxDecoration(
          color: sheetBg,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          border: Border(top: BorderSide(color: borderCol, width: 0.6)),
        ),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: isDark ? const Color(0xFF48484A) : const Color(0xFFC7C7CC),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
                child: Row(
                  children: [
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      minimumSize: Size.zero,
                      onPressed: () => Navigator.pop(context),
                      child: const Text('Cancel', style: TextStyle(fontSize: 15, color: AppleColors.systemBlue)),
                    ),
                    Expanded(
                      child: Text(
                        widget.existing != null ? 'Edit Connection' : 'Add Network Storage',
                        textAlign: TextAlign.center,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: primaryText,
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                        ),
                      ),
                    ),
                    CupertinoButton(
                      padding: EdgeInsets.zero,
                      minimumSize: Size.zero,
                      onPressed: _submit,
                      child: const Text(
                        'Save & Connect',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: AppleColors.systemBlue,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Divider(height: 0.5, thickness: 0.5, color: borderCol),
              Flexible(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, viewInsetsBottom + 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: double.infinity,
                        child: CupertinoSlidingSegmentedControl<ProtocolType>(
                          groupValue: _selectedProtocol,
                          backgroundColor: isDark ? const Color(0xFF141416) : AppleColors.lightElevated,
                          thumbColor: AppleColors.systemBlue,
                          children: {
                            ProtocolType.smb: _segmentLabel('SMB', _selectedProtocol == ProtocolType.smb, isDark),
                            ProtocolType.webdav:
                                _segmentLabel('WebDAV', _selectedProtocol == ProtocolType.webdav, isDark),
                            ProtocolType.sftp: _segmentLabel('SFTP', _selectedProtocol == ProtocolType.sftp, isDark),
                            // FTP servers can't be opened. Only listed to edit one saved earlier
                            if (widget.existing?.protocol == ProtocolType.ftp)
                              ProtocolType.ftp: _segmentLabel('FTP', _selectedProtocol == ProtocolType.ftp, isDark),
                          },
                          onValueChanged: (val) {
                            if (val == null) return;
                            setState(() {
                              _selectedProtocol = val;
                              _portController.text = NetworkConnection.defaultPortFor(val).toString();
                              _useHttps = val == ProtocolType.webdav;
                            });
                          },
                        ),
                      ),
                      const SizedBox(height: 6),
                      Center(
                        child: Text(
                          _protocolSubtitle(_selectedProtocol),
                          style: TextStyle(color: secondaryText, fontSize: 12),
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'SERVER DETAILS',
                        style: TextStyle(
                          color: secondaryText,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.6,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: borderCol, width: 0.6),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            _buildInputField(
                              controller: _nameController,
                              placeholder: 'Display Name (e.g. ZimaOS, Synology)',
                              prefixIcon: CupertinoIcons.tag,
                              isDark: isDark,
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Expanded(
                                  child: _buildInputField(
                                    controller: _hostController,
                                    placeholder: 'Server IP (e.g. 192.168.1.100)',
                                    prefixIcon: CupertinoIcons.globe,
                                    autocorrect: false,
                                    keyboardType: TextInputType.url,
                                    isDark: isDark,
                                    onChanged: (_) {
                                      if (_validationError != null) {
                                        setState(() => _validationError = null);
                                      }
                                    },
                                  ),
                                ),
                                const SizedBox(width: 8),
                                SizedBox(
                                  width: 88,
                                  child: _buildInputField(
                                    controller: _portController,
                                    placeholder: 'Port',
                                    autocorrect: false,
                                    textAlign: TextAlign.center,
                                    keyboardType: TextInputType.number,
                                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                                    isDark: isDark,
                                    onChanged: (text) {
                                      final port = int.tryParse(text);
                                      if (_httpsPorts.contains(port)) setState(() => _useHttps = true);
                                      if (port == 80 || port == 5005) setState(() => _useHttps = false);
                                    },
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            _buildInputField(
                              controller: _remoteController,
                              placeholder: 'Away from home: Tailscale address (optional)',
                              prefixIcon: CupertinoIcons.location,
                              autocorrect: false,
                              keyboardType: TextInputType.url,
                              isDark: isDark,
                            ),
                            if (_validationError != null) ...[
                              const SizedBox(height: 6),
                              Text(
                                _validationError!,
                                style: const TextStyle(color: AppleColors.systemRed, fontSize: 12),
                              ),
                            ],
                            if (_selectedProtocol == ProtocolType.webdav) ...[
                              const SizedBox(height: 10),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      'Secure connection (HTTPS)',
                                      style: TextStyle(color: primaryText, fontSize: 14.5),
                                    ),
                                  ),
                                  CupertinoSwitch(
                                    key: const ValueKey('webdav_https'),
                                    value: _useHttps,
                                    activeTrackColor: AppleColors.systemBlue,
                                    onChanged: _setHttps,
                                  ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 10),
                            _buildInputField(
                              controller: _shareController,
                              placeholder: 'Shared Folder (optional)',
                              prefixIcon: CupertinoIcons.folder,
                              autocorrect: false,
                              isDark: isDark,
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 8),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Text(
                          'Tip: Leave Shared Folder blank to browse all drives/pools on ZimaOS, CasaOS, or NAS. '
                          'With a Tailscale address (100.x.x.x or name.ts.net), AeroFiles switches Tailscale on '
                          'by itself when you are away from home, and off again afterwards.',
                          style: TextStyle(color: secondaryText, fontSize: 11.5),
                        ),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'AUTHENTICATION',
                        style: TextStyle(
                          color: secondaryText,
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.6,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: borderCol, width: 0.6),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                Container(
                                  width: 30,
                                  height: 30,
                                  decoration: BoxDecoration(
                                    color: AppleColors.systemBlue.withValues(alpha: 0.16),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: const Icon(
                                    CupertinoIcons.person_crop_circle,
                                    size: 18,
                                    color: AppleColors.systemBlue,
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Anonymous / Guest Access',
                                        style: TextStyle(
                                          color: primaryText,
                                          fontSize: 14.5,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        'Connect without username & password',
                                        style: TextStyle(color: secondaryText, fontSize: 11.5),
                                      ),
                                    ],
                                  ),
                                ),
                                CupertinoSwitch(
                                  value: _isAnonymous,
                                  activeTrackColor: AppleColors.systemBlue,
                                  onChanged: (val) => setState(() => _isAnonymous = val),
                                ),
                              ],
                            ),
                            if (!_isAnonymous) ...[
                              const SizedBox(height: 12),
                              _buildInputField(
                                controller: _userController,
                                placeholder: 'Username',
                                prefixIcon: CupertinoIcons.person,
                                autocorrect: false,
                                isDark: isDark,
                              ),
                              const SizedBox(height: 10),
                              _buildInputField(
                                controller: _passController,
                                placeholder: 'Password',
                                prefixIcon: CupertinoIcons.lock,
                                obscureText: _obscurePassword,
                                autocorrect: false,
                                textInputAction: TextInputAction.done,
                                isDark: isDark,
                                suffix: CupertinoButton(
                                  key: const ValueKey('network_password_visibility_toggle'),
                                  padding: const EdgeInsets.symmetric(horizontal: 10),
                                  minimumSize: Size.zero,
                                  onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                                  child: Semantics(
                                    label: _obscurePassword ? 'Show password' : 'Hide password',
                                    button: true,
                                    child: Icon(
                                      _obscurePassword ? CupertinoIcons.eye_slash_fill : CupertinoIcons.eye_fill,
                                      size: 18,
                                      color: secondaryText,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _segmentLabel(String text, bool selected, bool isDark) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 4),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 13,
          fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
          color: selected
              ? Colors.white
              : (isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight),
        ),
      ),
    );
  }
}
