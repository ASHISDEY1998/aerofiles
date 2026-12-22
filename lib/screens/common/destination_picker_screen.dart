import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../models/aerolink_models.dart';
import '../../models/network_connection.dart';
import '../../models/usb_drive_info.dart';
import '../../models/vfs_node.dart';
import '../../services/security/encrypted_folder_service.dart';
import '../../services/security/encrypted_folder_vfs.dart';
import '../../services/settings_service.dart';
import '../security/encrypted_folder_unlock.dart';
import '../../services/usb_service.dart';
import '../../services/network/aerolink_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/sftp_vfs.dart';
import '../../services/network/server_route.dart';
import '../../services/vfs/smb_vfs.dart';
import '../../services/vfs/webdav_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_toast.dart';
import '../../widgets/breadcrumb_bar.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/file_prompts.dart';

class DestinationPickerScreen extends StatefulWidget {
  final String actionTitle; // 'Copy to' or 'Move to'
  final List<VfsNode> itemsToTransfer;
  final LocalVfs localVfs;
  final VfsProvider? initialVfs;
  final String? initialPath;

  /// Only folders on this phone, without the Network tab (e.g. where to save a new ZIP).
  final bool localOnly;

  const DestinationPickerScreen({
    super.key,
    required this.actionTitle,
    required this.itemsToTransfer,
    required this.localVfs,
    this.initialVfs,
    this.initialPath,
    this.localOnly = false,
  });

  static String _normalize(String path) {
    final trimmed = path.trim();
    if (trimmed == '/') return '/';
    var res = trimmed;
    while (res.length > 1 && res.endsWith('/')) {
      res = res.substring(0, res.length - 1);
    }
    return res;
  }

  /// Returns the one-level-up parent path bounded by [rootPath], or `null` when already at root.
  @visibleForTesting
  static String? parentPathFor(String currentPath, String rootPath) {
    final normCurrent = _normalize(currentPath);
    final normRoot = _normalize(rootPath);
    if (normCurrent == normRoot || normCurrent.isEmpty) return null;

    final rawParent = p.posix.dirname(normCurrent);
    if (normRoot.isEmpty) {
      return (rawParent == '.' || rawParent == '/') ? '' : rawParent;
    }

    if (rawParent == '.' || rawParent.length < normRoot.length) {
      return normRoot;
    }
    if (rawParent == normRoot || normRoot == '/' || rawParent.startsWith('$normRoot/')) {
      return rawParent;
    }
    return normRoot;
  }

  @override
  State<DestinationPickerScreen> createState() => _DestinationPickerScreenState();
}

class _DestinationPickerScreenState extends State<DestinationPickerScreen> {
  int _selectedTab = 0; // 0: Local Storage, 1: Network Storage
  late VfsProvider _currentVfs;
  late String _currentPath;
  late String _localRootPath;
  String _localRootName = 'Main';
  List<VfsNode> _folders = [];
  String? _errorMessage;
  bool _isLoading = true;
  bool _isReturningTarget = false;

  VfsProvider? _activeNetworkVfs;
  VfsProvider? _ownedNetworkVfs;
  NetworkConnection? _selectedConnection;
  AeroLinkDevice? _selectedDevice;
  String? _lastLocalPath;
  String? _lastNetworkPath;
  late final Future<String> _downloadsPathFuture;

  List<NetworkConnection> get _availableConnections {
    return SettingsService.instance.savedConnections;
  }

  /// Paired AeroLink devices that are online now, so files can go to them too.
  List<AeroLinkDevice> get _aeroLinkDevices => AeroLinkService.instance.nearbyDevices.value
      .where((d) => d.isPaired && d.isOnline)
      .toList();

  int get _networkTargetCount => _availableConnections.length + _aeroLinkDevices.length;

  /// On an AeroLink device: false at the top (the list of shared folders) and in folders
  /// its owner keeps view-only.
  bool get _aeroLinkWritableHere {
    final vfs = _currentVfs;
    return vfs is! AeroLinkVfs || vfs.canWrite(_currentPath);
  }

  void _disposeOwnedNetworkVfs() {
    if (_ownedNetworkVfs is SmbVfs) {
      (_ownedNetworkVfs as SmbVfs).dispose();
    } else if (_ownedNetworkVfs is SftpVfs) {
      (_ownedNetworkVfs as SftpVfs).dispose();
    }
    _ownedNetworkVfs = null;
  }

  @override
  void initState() {
    super.initState();
    final mainRoot = widget.localVfs.rootPath;
    _downloadsPathFuture = widget.localVfs.getDownloadsPath();
    _localRootPath = mainRoot;
    _localRootName = 'Main';
    _selectedConnection = _availableConnections.isNotEmpty ? _availableConnections.first : null;

    final initVfs = widget.initialVfs;
    final initPath = widget.initialPath;

    if (initVfs != null && initVfs is! LocalVfs) {
      _selectedTab = 1;
      _activeNetworkVfs = initVfs;
      _currentVfs = initVfs;
      _currentPath = initPath ?? initVfs.rootPath;
      _lastLocalPath = mainRoot;
      _lastNetworkPath = _currentPath;

      final match = _availableConnections.where((c) => c.id == initVfs.providerId);
      if (initVfs is AeroLinkVfs) {
        _selectedDevice = initVfs.device;
      } else if (match.isNotEmpty) {
        _selectedConnection = match.first;
      } else if (initVfs is SmbVfs) {
        _selectedConnection = initVfs.connection;
      } else if (initVfs is SftpVfs) {
        _selectedConnection = initVfs.connection;
      } else if (initVfs is WebDavVfs) {
        _selectedConnection = initVfs.connection;
      }
    } else {
      _selectedTab = 0;
      _currentVfs = widget.localVfs;
      _currentPath = (initVfs is LocalVfs && initPath != null && initPath.isNotEmpty)
          ? initPath
          : mainRoot;
      for (final drive in UsbService.instance.usbDrives.value) {
        if (_currentPath == drive.path || _currentPath.startsWith('${drive.path}/')) {
          _localRootPath = drive.path;
          _localRootName = drive.name;
          break;
        }
      }
      _lastLocalPath = _currentPath;
    }

    UsbService.instance.refresh();
    _loadDirectory();
  }

  @override
  void dispose() {
    // Only dispose a network VFS created inside this screen that is not handed back for transfer.
    // An encrypted-folder wrapper handed back keeps its inner (the owned VFS) alive for the transfer.
    final cur = _currentVfs;
    final wrapsOwned = cur is EncryptedFolderVfs && identical(cur.inner, _ownedNetworkVfs);
    final returningOwned = _isReturningTarget && (identical(cur, _ownedNetworkVfs) || wrapsOwned);
    if (!returningOwned) {
      _disposeOwnedNetworkVfs();
    }
    super.dispose();
  }

  Future<void> _loadDirectory() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final items = await _currentVfs.listDirectory(_currentPath);
      debugPrint('[DestinationPicker] Path: "$_currentPath", total items: ${items.length}');
      // An encrypted folder as a destination: unlock it and switch to the encrypting layer so files
      // chosen to go here are encrypted (never written as hidden plaintext).
      if (_currentVfs is! EncryptedFolderVfs && EncryptedFolderService.instance.listingIsEncrypted(items)) {
        if (!mounted) return;
        final label = p.basename(_currentPath).isEmpty ? 'Encrypted folder' : p.basename(_currentPath);
        // Saving into the vault is a write: require a fresh fingerprint/password confirmation.
        final enc = await unlockEncryptedFolder(context, _currentVfs, _currentPath, label, requireFreshAuth: true);
        if (!mounted) return;
        if (enc == null) {
          _navigateUp(); // cancelled: step back out of the locked folder
          return;
        }
        setState(() {
          _currentVfs = enc;
          _currentPath = enc.rootPath;
          _lastNetworkPath = _currentPath;
        });
        await _loadDirectory();
        return;
      }
      if (mounted) {
        setState(() {
          _folders = items.where((e) {
            if (!e.isDirectory) return false;
            if (!SettingsService.instance.showHiddenFiles && e.name.startsWith('.')) {
              return false;
            }
            return true;
          }).toList();
          debugPrint('[DestinationPicker] filtered folders: ${_folders.map((e) => e.name).toList()}');
          _isLoading = false;
        });
      }
    } catch (e, stack) {
      debugPrint('[DestinationPicker] Error: $e\n$stack');
      if (mounted) {
        setState(() {
          _folders = [];
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
          _isLoading = false;
        });
      }
    }
  }

  void _navigateTo(String path) {
    setState(() {
      _currentPath = path;
      if (_selectedTab == 0) {
        _lastLocalPath = path;
      } else {
        _lastNetworkPath = path;
      }
    });
    _loadDirectory();
  }

  bool _navigateUp() {
    final activeRoot = _selectedTab == 0 ? _localRootPath : _currentVfs.rootPath;
    final parent = DestinationPickerScreen.parentPathFor(_currentPath, activeRoot);
    if (parent == null) return true;
    _navigateTo(parent);
    return false;
  }

  Future<void> _connectToNetwork(NetworkConnection conn) async {
    setState(() {
      _isLoading = true;
      _selectedConnection = conn;
      _selectedDevice = null;
    });

    _disposeOwnedNetworkVfs();
    _activeNetworkVfs = null;

    try {
      if (conn.hasRemote) {
        final route = await ServerRoute.reach(conn);
        conn = route.connection ??
            (throw Exception(route.problem == RouteProblem.noTailscale
                ? 'it is not on this network. Install Tailscale to reach it away from home.'
                : 'it did not answer at home or through Tailscale.'));
      }
      if (conn.protocol == ProtocolType.smb) {
        final smb = SmbVfs(conn);
        await smb.connect();
        _ownedNetworkVfs = smb;
      } else if (conn.protocol == ProtocolType.sftp) {
        _ownedNetworkVfs = SftpVfs(conn);
      } else if (conn.protocol == ProtocolType.webdav) {
        _ownedNetworkVfs = WebDavVfs(conn);
      } else {
        throw Exception('Unsupported network protocol: ${conn.protocolName}');
      }

      _activeNetworkVfs = _ownedNetworkVfs;
      _currentVfs = _activeNetworkVfs!;
      _currentPath = _activeNetworkVfs!.rootPath;
      _lastNetworkPath = _currentPath;
      await _loadDirectory();
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        AeroToast.show(
          context,
          message: 'Failed to connect to ${conn.name}: $e',
          tone: AeroToastTone.error,
        );
      }
    }
  }

  Future<void> _connectToDevice(AeroLinkDevice device) async {
    final token = device.authToken;
    if (token == null || token.isEmpty) return;
    setState(() {
      _isLoading = true;
      _selectedDevice = device;
    });
    _disposeOwnedNetworkVfs();
    final vfs = AeroLinkVfs(device: device, authToken: token);
    _ownedNetworkVfs = vfs;
    _activeNetworkVfs = vfs;
    _currentVfs = vfs;
    _currentPath = vfs.rootPath;
    _lastNetworkPath = _currentPath;
    await _loadDirectory();
  }

  /// Opens the first place the network tab can show: a saved server, else an AeroLink device.
  void _openFirstNetworkTarget() {
    if (_availableConnections.isNotEmpty) {
      _connectToNetwork(_selectedConnection ?? _availableConnections.first);
      return;
    }
    final devices = _aeroLinkDevices;
    if (devices.isNotEmpty) {
      _connectToDevice(devices.first);
      return;
    }
    setState(() {
      _folders = [];
      _errorMessage = 'No saved servers or paired AeroLink devices nearby';
      _isLoading = false;
    });
  }

  void _showConnectionSwitcher() {
    showCupertinoModalPopup(
      context: context,
      builder: (ctx) => AeroActionSheet(
        title: const Text('Select Network Storage'),
        actions: [
          ..._availableConnections.map((conn) {
          final isSelected = _selectedDevice == null && conn.id == _selectedConnection?.id;
          return AeroSheetAction(
            icon: CupertinoIcons.rectangle_stack,
            label: conn.name,
            subtitle: conn.host,
            selected: isSelected,
            onPressed: () {
              Navigator.pop(ctx);
              _connectToNetwork(conn);
            },
          );
          }),
          ..._aeroLinkDevices.map((device) => AeroSheetAction(
                icon: CupertinoIcons.antenna_radiowaves_left_right,
                label: device.deviceName,
                subtitle: 'AeroLink',
                selected: device.deviceId == _selectedDevice?.deviceId,
                onPressed: () {
                  Navigator.pop(ctx);
                  _connectToDevice(device);
                },
              )),
        ],
      ),
    );
  }

  Future<void> _showCreateFolderDialog() async {
    if (_selectedTab == 1 && _currentPath.isEmpty) {
      AeroToast.show(
        context,
        message: 'Please select a storage drive first to create a folder.',
        tone: AeroToastTone.warning,
      );
      return;
    }

    final name = await askFolderName(context);
    if (name == null) return;
    final created = await _currentVfs.createDirectory(_currentPath, name);
    if (!mounted) return;
    if (!created) {
      AeroToast.show(
        context,
        message: 'Could not create the folder "$name"',
        tone: AeroToastTone.warning,
      );
    }
    _loadDirectory();
  }

  String get _networkSegmentLabel {
    if (_selectedDevice != null ||
        (_selectedConnection == null && _availableConnections.isEmpty && _aeroLinkDevices.isNotEmpty)) {
      return 'Network (AeroLink)';
    }
    final proto = _selectedConnection?.protocol;
    switch (proto) {
      case ProtocolType.webdav:
        return 'Network (WebDAV)';
      case ProtocolType.sftp:
        return 'Network (SFTP)';
      case ProtocolType.ftp:
        return 'Network (FTP)';
      case ProtocolType.gdrive:
        return 'Network (Drive)';
      case ProtocolType.smb:
      case null:
      default:
        return 'Network (SMB)';
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bool isSmbRoot = _selectedTab == 1 &&
        _currentVfs is SmbVfs &&
        (_currentPath.isEmpty || _currentPath == '/');
    // An AeroLink device takes files only inside a shared folder its owner opened for changes
    final bool aeroLinkBlocked = _selectedTab == 1 && !_aeroLinkWritableHere;
    final bool atAeroLinkTop = aeroLinkBlocked && (_currentPath.isEmpty || _currentPath == '/');
    final bool cannotPick = isSmbRoot || aeroLinkBlocked;
    final activeRoot = _selectedTab == 0 ? _localRootPath : _currentVfs.rootPath;
    final bool canGoUp = DestinationPickerScreen.parentPathFor(_currentPath, activeRoot) != null;

    return PopScope(
      canPop: !canGoUp,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        _navigateUp();
      },
      child: Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: Text('${widget.actionTitle} (${widget.itemsToTransfer.length} items)'),
        leading: IconButton(
          icon: const Icon(CupertinoIcons.xmark),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          IconButton(
            icon: const Icon(CupertinoIcons.folder_badge_plus),
            onPressed: _showCreateFolderDialog,
          ),
        ],
      ),
      body: Column(
        children: [
          // Segmented Control: Local vs Network Storage
          if (!widget.localOnly)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: SizedBox(
              width: double.infinity,
              child: CupertinoSegmentedControl<int>(
                groupValue: _selectedTab,
                selectedColor: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                unselectedColor: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                borderColor: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
                children: {
                  0: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8, horizontal: 6),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(CupertinoIcons.device_phone_portrait, size: 14),
                        SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            'Local Storage',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                  1: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        const Icon(CupertinoIcons.globe, size: 14),
                        const SizedBox(width: 6),
                        Flexible(
                          child: Text(
                            _networkSegmentLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  ),
                },
                onValueChanged: (tab) {
                  setState(() => _selectedTab = tab);
                  if (tab == 0) {
                    _currentVfs = widget.localVfs;
                    _currentPath = _lastLocalPath ?? _localRootPath;
                    _loadDirectory();
                  } else {
                    if (_activeNetworkVfs != null) {
                      _currentVfs = _activeNetworkVfs!;
                      _currentPath = _lastNetworkPath ?? _activeNetworkVfs!.rootPath;
                      _loadDirectory();
                    } else {
                      _openFirstNetworkTarget();
                    }
                  }
                },
              ),
            ),
          ),

          // Quick Local / Downloads / USB Drive location switcher pills
          if (_selectedTab == 0)
            ValueListenableBuilder<List<UsbDriveInfo>>(
              valueListenable: UsbService.instance.usbDrives,
              builder: (context, drives, _) {
                return FutureBuilder<String>(
                  future: _downloadsPathFuture,
                  builder: (context, dlSnap) {
                    final dlPath = dlSnap.data;
                    final mainRoot = widget.localVfs.rootPath;
                    final isOnDl = dlPath != null &&
                        (_currentPath == dlPath || _currentPath.startsWith('$dlPath/'));
                    final isOnMain = _localRootPath == mainRoot && !isOnDl;

                    return SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                      child: Row(
                        children: [
                          _locationChip(
                            icon: CupertinoIcons.device_phone_portrait,
                            label: 'Main Storage',
                            selected: isOnMain,
                            isDark: isDark,
                            onTap: () {
                              setState(() {
                                _localRootPath = mainRoot;
                                _localRootName = 'Main';
                                _currentPath = mainRoot;
                                _lastLocalPath = mainRoot;
                              });
                              _loadDirectory();
                            },
                          ),
                          if (dlPath != null) ...[
                            const SizedBox(width: 8),
                            _locationChip(
                              icon: CupertinoIcons.arrow_down_circle_fill,
                              label: 'Downloads',
                              selected: isOnDl,
                              isDark: isDark,
                              onTap: () {
                                setState(() {
                                  _localRootPath = mainRoot;
                                  _localRootName = 'Main';
                                  _currentPath = dlPath;
                                  _lastLocalPath = dlPath;
                                });
                                _loadDirectory();
                              },
                            ),
                          ],
                          for (final drive in drives) ...[
                            const SizedBox(width: 8),
                            _locationChip(
                              icon: CupertinoIcons.circle_grid_hex_fill,
                              label: drive.name,
                              selected: _localRootPath == drive.path,
                              isDark: isDark,
                              onTap: () {
                                setState(() {
                                  _localRootPath = drive.path;
                                  _localRootName = drive.name;
                                  _currentPath = drive.path;
                                  _lastLocalPath = drive.path;
                                });
                                _loadDirectory();
                              },
                            ),
                          ],
                        ],
                      ),
                    );
                  },
                );
              },
            ),

          // Network Connection Info Bar when on SMB tab
          if (_selectedTab == 1)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
                    width: 0.5,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      _selectedDevice != null
                          ? CupertinoIcons.antenna_radiowaves_left_right
                          : CupertinoIcons.cloud,
                      size: 16,
                      color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _selectedDevice?.deviceName ?? _selectedConnection?.name ?? _currentVfs.displayName,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                        ),
                      ),
                    ),
                    if (_networkTargetCount > 1)
                      CupertinoButton(
                        padding: EdgeInsets.zero,
                        minimumSize: Size.zero,
                        onPressed: _showConnectionSwitcher,
                        child: Row(
                          children: [
                            Text(
                              'Switch',
                              style: TextStyle(
                                fontSize: 12,
                                color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                              ),
                            ),
                            Icon(
                              CupertinoIcons.chevron_up_chevron_down,
                              size: 12,
                              color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
              ),
            ),

          // Breadcrumbs
          BreadcrumbBar(
            currentPath: _currentPath,
            rootPath: _selectedTab == 0 ? _localRootPath : _currentVfs.rootPath,
            rootName: _selectedTab == 0 ? _localRootName : _currentVfs.displayName,
            onPathSelected: _navigateTo,
            onNavigateUp: canGoUp ? _navigateUp : null,
          ),

          // Directory Listing
          Expanded(
            child: _isLoading
                ? const Center(child: CupertinoActivityIndicator())
                : _folders.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.folder,
                              size: 48,
                              color: isDark ? AppleColors.darkTertiary : AppleColors.lightBorderStroke,
                            ),
                            const SizedBox(height: 12),
                            Text(
                              _errorMessage ?? 'No subfolders here',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                fontSize: 14,
                              ),
                            ),
                            const SizedBox(height: 12),
                            CupertinoButton(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                              color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
                              borderRadius: BorderRadius.circular(10),
                              onPressed: _showCreateFolderDialog,
                              child: Text(
                                'Create Subfolder',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
                        itemCount: _folders.length,
                        itemBuilder: (context, index) {
                          final f = _folders[index];
                          final bool isDrive = _selectedTab == 1 && _currentPath.isEmpty;

                          return ListTile(
                            leading: Icon(
                              isDrive ? CupertinoIcons.archivebox_fill : CupertinoIcons.folder_fill,
                              color: isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight,
                              size: 28,
                            ),
                            title: Text(
                              f.name,
                              style: TextStyle(
                                color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            subtitle: isDrive
                                ? Text(
                                    'Network Storage Drive',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                                    ),
                                  )
                                : null,
                            trailing: const Icon(CupertinoIcons.chevron_right, size: 14),
                            onTap: () => _navigateTo(f.path),
                          );
                        },
                      ),
          ),

          // Bottom Action Bar: "Copy / Move Here"
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: isDark ? AppleColors.darkCard : AppleColors.lightCard,
              border: Border(
                top: BorderSide(
                  color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke,
                  width: 0.5,
                ),
              ),
            ),
            child: SafeArea(
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'Target: ${_currentVfs.displayName}',
                          style: TextStyle(
                            fontSize: 11,
                            color: isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight,
                          ),
                        ),
                        Text(
                          _currentPath.isEmpty
                              ? '/'
                              : (_selectedTab == 0 && _currentPath == _localRootPath
                                  ? _localRootName
                                  : p.posix.basename(_currentPath)),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                            color: isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  CupertinoButton(
                    color: cannotPick
                        ? (isDark ? AppleColors.darkTertiary : AppleColors.lightBorderStroke)
                        : (isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight),
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    borderRadius: BorderRadius.circular(14),
                    onPressed: cannotPick
                        ? null
                        : () {
                            _isReturningTarget = true;
                            Navigator.pop(context, {
                              'targetPath': _currentPath,
                              'targetVfs': _currentVfs,
                              'path': _currentPath,
                              'vfs': _currentVfs,
                            });
                          },
                    child: Text(
                      isSmbRoot
                          ? 'Select a Drive/Folder'
                          : atAeroLinkTop
                              ? 'Select a Shared Folder'
                              : aeroLinkBlocked
                                  ? 'View-only Folder'
                                  : '${widget.actionTitle} Here',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: cannotPick ? Colors.white54 : Colors.white,
                        fontSize: 14,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    ),
    );
  }

  Widget _locationChip({
    required IconData icon,
    required String label,
    required bool selected,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    final activeColor = isDark ? AppleColors.systemBlue : AppleColors.systemBlueLight;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected
              ? activeColor.withValues(alpha: 0.2)
              : (isDark ? AppleColors.darkCard : AppleColors.lightCard),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: selected
                ? activeColor
                : (isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke),
            width: selected ? 1.0 : 0.6,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: selected ? activeColor : AppleColors.systemTeal),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: selected
                    ? activeColor
                    : (isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
