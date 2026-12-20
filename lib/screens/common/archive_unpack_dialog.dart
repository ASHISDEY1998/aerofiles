import 'dart:io';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../models/vfs_node.dart';
import '../../services/archive_service.dart';
import '../../services/file_operation_service.dart';
import '../../services/vfs/aerolink_vfs.dart';
import '../../services/vfs/local_vfs.dart';
import '../../services/vfs/vfs_provider.dart';
import '../../theme/apple_theme.dart';
import 'destination_picker_screen.dart';

class ArchiveUnpackOutcome {
  final bool success;
  final String outputPath;
  final VfsProvider? outputVfs;
  final bool openTargetFolder;

  const ArchiveUnpackOutcome({
    required this.success,
    required this.outputPath,
    this.outputVfs,
    this.openTargetFolder = false,
  });
}

class ArchiveUnpackSheet extends StatefulWidget {
  final VfsNode archiveNode;
  final VfsProvider? sourceVfs;
  final LocalVfs localVfs;

  const ArchiveUnpackSheet({
    super.key,
    required this.archiveNode,
    this.sourceVfs,
    required this.localVfs,
  });

  static Future<ArchiveUnpackOutcome?> show(
    BuildContext context, {
    required VfsNode archiveNode,
    VfsProvider? sourceVfs,
    required LocalVfs localVfs,
  }) {
    return showCupertinoModalPopup<ArchiveUnpackOutcome>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.65),
      builder: (_) => ArchiveUnpackSheet(
        archiveNode: archiveNode,
        sourceVfs: sourceVfs,
        localVfs: localVfs,
      ),
    );
  }

  @override
  State<ArchiveUnpackSheet> createState() => _ArchiveUnpackSheetState();
}

class _ArchiveUnpackSheetState extends State<ArchiveUnpackSheet> {
  final _passwordController = TextEditingController();

  bool _isInspecting = true;
  ArchiveInspectResult? _inspectResult;

  late String _destinationDir;
  VfsProvider? _destinationVfs;
  bool _createSubfolder = true;
  bool _needsPassword = false;
  bool _showPasswordField = false;

  bool _isExtracting = false;
  bool _isCancelled = false;
  double _progress = 0.0;
  String _currentEntry = '';
  int _processedCount = 0;

  bool _isDone = false;
  String? _completedOutputPath;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    // Unpack next to the archive, also on a server. Only a view-only AeroLink folder, or an
    // archive without a server to write to, goes to this phone's Downloads instead.
    final source = widget.sourceVfs;
    final folder = p.posix.dirname(widget.archiveNode.path);
    final onServer = widget.archiveNode.remoteStorageId != null || widget.archiveNode.path.startsWith('http');
    final cannotWriteThere = widget.archiveNode.path.startsWith('http') ||
        (onServer && (source == null || source is LocalVfs || source is! NetworkTransfers)) ||
        (source is AeroLinkVfs && !source.canWrite(folder));

    if (cannotWriteThere) {
      _destinationVfs = widget.localVfs;
      _destinationDir = widget.localVfs.rootPath;
      widget.localVfs.getDownloadsPath().then((dl) {
        if (mounted) setState(() => _destinationDir = dl);
      });
    } else {
      _destinationVfs = widget.sourceVfs ?? widget.localVfs;
      _destinationDir = p.dirname(widget.archiveNode.path);
    }

    _inspect();
  }

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _inspect() async {
    setState(() {
      _isInspecting = true;
      _errorMessage = null;
    });

    final isLocalArchive =
        widget.archiveNode.remoteStorageId == null && !widget.archiveNode.path.startsWith('http');

    if (!isLocalArchive) {
      final formatLabel = ArchiveService.detectFormatLabel(widget.archiveNode.name);
      final supported = ArchiveService.isSupportedArchive(widget.archiveNode.name);
      if (mounted) {
        setState(() {
          _inspectResult = ArchiveInspectResult(
            isSupported: supported,
            formatLabel: formatLabel,
            fileCount: 1,
            totalUncompressedBytes: widget.archiveNode.size,
            errorMessage: supported
                ? null
                : 'Direct in-app unpacking is not available for ${p.extension(widget.archiveNode.name).toUpperCase()} files yet.',
          );
          _isInspecting = false;
        });
      }
      return;
    }

    final res = await ArchiveService.instance.inspectArchive(
      widget.archiveNode.path,
      password: _passwordController.text,
    );

    if (mounted) {
      setState(() {
        _inspectResult = res;
        _needsPassword = res.requiresPassword;
        if (res.requiresPassword) _showPasswordField = true;
        _isInspecting = false;
      });
    }
  }

  Future<void> _pickDestination() async {
    final result = await Navigator.of(context).push<Map<String, dynamic>>(
      CupertinoPageRoute(
        fullscreenDialog: true,
        builder: (_) => DestinationPickerScreen(
          actionTitle: 'Unpack',
          itemsToTransfer: [widget.archiveNode],
          localVfs: widget.localVfs,
          initialVfs: _destinationVfs,
          initialPath: _destinationDir,
        ),
      ),
    );

    if (result != null && mounted) {
      final path = (result['targetPath'] ?? result['path']) as String?;
      final vfs = (result['targetVfs'] ?? result['vfs']) as VfsProvider?;
      if (path != null && path.isNotEmpty) {
        setState(() {
          _destinationDir = path;
          _destinationVfs = vfs ?? widget.localVfs;
        });
      }
    }
  }

  Future<void> _startExtract() async {
    if (_isExtracting) return;

    setState(() {
      _isExtracting = true;
      _isCancelled = false;
      _progress = 0.0;
      _currentEntry = 'Preparing archive...';
      _processedCount = 0;
      _errorMessage = null;
    });

    String localArchivePath = widget.archiveNode.path;
    Directory? tempDownloadDir;

    try {
      // If source archive lives on remote VFS, download locally first for extraction
      if (widget.archiveNode.remoteStorageId != null && widget.sourceVfs != null && widget.sourceVfs is! LocalVfs) {
        // Keep the archive's own name: the folder it unpacks into is named after it
        final tempDir = await Directory.systemTemp.createTemp('aerofiles_src_');
        tempDownloadDir = tempDir;
        final cached = File(p.join(tempDir.path, p.basename(widget.archiveNode.name)));
        setState(() => _currentEntry = 'Downloading archive from ${widget.sourceVfs!.displayName}...');
        final source = widget.sourceVfs;
        final ok = source is NetworkTransfers &&
            await (source as NetworkTransfers).readToLocalFile(
              widget.archiveNode.path,
              cached,
              isCanceled: () => _isCancelled,
              onProgress: (received, total) {
                final progress = total > 0 ? received / total : 0.0;
                // Redrawing for every small block would slow the download down
                if (mounted && !_isCancelled && progress - _progress >= 0.01) setState(() => _progress = progress);
              },
            );
        if (_isCancelled) throw Exception('Extraction cancelled.');
        if (!ok || !await cached.exists()) {
          throw Exception('Could not download "${widget.archiveNode.name}" for unpacking.');
        }
        if (mounted) setState(() => _progress = 0.0);
        localArchivePath = cached.path;
      }

      final result = await ArchiveService.instance.extractArchive(
        archivePath: localArchivePath,
        destinationDir: _destinationDir,
        destinationVfs: _destinationVfs,
        password: _passwordController.text,
        createSubfolder: _createSubfolder,
        isCancelled: () => _isCancelled,
        onProgress: (p, entry, count) {
          if (mounted && !_isCancelled) {
            setState(() {
              _progress = p;
              _currentEntry = entry;
              _processedCount = count;
            });
          }
        },
      );

      if (!mounted) return;

      if (result.cancelled) {
        setState(() {
          _isExtracting = false;
          _errorMessage = 'Extraction cancelled.';
        });
      } else if (!result.success) {
        setState(() {
          _isExtracting = false;
          _needsPassword = result.requiresPassword;
          if (result.requiresPassword) _showPasswordField = true;
          _errorMessage = result.errorMessage ?? 'Failed to unpack archive.';
        });
      } else {
        setState(() {
          _isExtracting = false;
          _isDone = true;
          _processedCount = result.extractedFiles;
          _completedOutputPath = result.outputPath;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _isExtracting = false;
          _errorMessage = e.toString().replaceFirst('Exception: ', '');
        });
      }
    } finally {
      try {
        await tempDownloadDir?.delete(recursive: true);
      } catch (_) {}
    }
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String get _friendlyDestPath {
    final vfs = _destinationVfs;
    if (vfs != null && vfs is! LocalVfs) {
      final inside = _destinationDir.replaceAll(RegExp(r'^/+'), '');
      return inside.isEmpty ? vfs.displayName : '${vfs.displayName}/$inside';
    }
    if (_destinationDir == '/storage/emulated/0') return 'Main Storage';
    if (_destinationDir.startsWith('/storage/emulated/0/')) {
      return _destinationDir.replaceFirst('/storage/emulated/0/', 'Main Storage/');
    }
    return _destinationDir;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textPrimary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final textSecondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    final cardBg = isDark ? AppleColors.darkCard : AppleColors.lightBackground;
    final inspect = _inspectResult;
    final isSupported = inspect?.isSupported ?? ArchiveService.isSupportedArchive(widget.archiveNode.name);

    return Material(
      color: Colors.transparent,
      child: DefaultTextStyle(
        style: TextStyle(
          color: textPrimary,
          decoration: TextDecoration.none,
          fontFamily: '.SF Pro Text',
        ),
        child: Container(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.86),
          decoration: BoxDecoration(
            color: isDark ? AppleColors.darkElevated : AppleColors.lightCard,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
          ),
          child: SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Grab handle
                  Center(
                    child: Container(
                      width: 38,
                      height: 4.5,
                      decoration: BoxDecoration(
                        color: isDark ? Colors.white24 : Colors.black26,
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Header
                  Row(
                    children: [
                      Container(
                        width: 44,
                        height: 44,
                        decoration: BoxDecoration(
                          color: AppleColors.systemIndigo.withValues(alpha: 0.18),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: const Icon(CupertinoIcons.archivebox_fill, color: AppleColors.systemIndigo, size: 24),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              widget.archiveNode.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: textPrimary,
                                fontSize: 16,
                                fontWeight: FontWeight.bold,
                                decoration: TextDecoration.none,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${ArchiveService.detectFormatLabel(widget.archiveNode.name)} • ${widget.archiveNode.formattedSize}',
                              style: TextStyle(
                                color: textSecondary,
                                fontSize: 12,
                                decoration: TextDecoration.none,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (!_isExtracting)
                        CupertinoButton(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size(32, 32),
                          onPressed: () => Navigator.of(context).pop(),
                          child: Icon(
                            CupertinoIcons.xmark_circle_fill,
                            color: isDark ? Colors.white38 : Colors.black26,
                            size: 24,
                          ),
                        ),
                    ],
                  ),

                  const SizedBox(height: 16),

                  if (_isDone) ...[
                    // Success state
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppleColors.systemGreen.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: AppleColors.systemGreen.withValues(alpha: 0.4), width: 0.8),
                      ),
                      child: Column(
                        children: [
                          const Icon(CupertinoIcons.checkmark_circle_fill, color: AppleColors.systemGreen, size: 42),
                          const SizedBox(height: 8),
                          Text(
                            'Unpacked $_processedCount ${_processedCount == 1 ? 'File' : 'Files'}',
                            style: TextStyle(
                              color: textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.bold,
                              decoration: TextDecoration.none,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _completedOutputPath ?? _destinationDir,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: TextStyle(color: textSecondary, fontSize: 12, decoration: TextDecoration.none),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: CupertinoButton(
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            color: cardBg,
                            borderRadius: BorderRadius.circular(14),
                            onPressed: () {
                              Navigator.of(context).pop(
                                ArchiveUnpackOutcome(
                                  success: true,
                                  outputPath: _completedOutputPath ?? _destinationDir,
                                  outputVfs: _destinationVfs,
                                  openTargetFolder: false,
                                ),
                              );
                            },
                            child: Text(
                              'Done',
                              style: TextStyle(color: textPrimary, fontWeight: FontWeight.w600, fontSize: 15),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: CupertinoButton.filled(
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            borderRadius: BorderRadius.circular(14),
                            onPressed: () {
                              Navigator.of(context).pop(
                                ArchiveUnpackOutcome(
                                  success: true,
                                  outputPath: _completedOutputPath ?? _destinationDir,
                                  outputVfs: _destinationVfs,
                                  openTargetFolder: true,
                                ),
                              );
                            },
                            child: const Text(
                              'Open Folder',
                              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 15),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ] else if (_isExtracting) ...[
                    // Extracting Progress UI
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: cardBg,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(
                                'Unpacking Archive...',
                                style: TextStyle(
                                  color: textPrimary,
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                              Text(
                                '${(_progress * 100).toInt()}%',
                                style: const TextStyle(
                                  color: AppleColors.systemBlue,
                                  fontSize: 14,
                                  fontWeight: FontWeight.bold,
                                  decoration: TextDecoration.none,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: LinearProgressIndicator(
                              value: _progress > 0 ? _progress : null,
                              minHeight: 7,
                              backgroundColor: isDark ? Colors.white12 : Colors.black12,
                              valueColor: const AlwaysStoppedAnimation<Color>(AppleColors.systemBlue),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            _currentEntry.isNotEmpty
                                ? '$_processedCount files • $_currentEntry'
                                : 'Extracting...',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: textSecondary, fontSize: 12, decoration: TextDecoration.none),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    CupertinoButton(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      color: AppleColors.systemRed.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(14),
                      onPressed: () {
                        setState(() => _isCancelled = true);
                      },
                      child: const Text(
                        'Cancel Unpack',
                        style: TextStyle(color: AppleColors.systemRed, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ] else ...[
                    // Configuration & Preview Body
                    if (_isInspecting)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Center(child: CupertinoActivityIndicator()),
                      )
                    else if (!isSupported) ...[
                      Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: AppleColors.systemOrange.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: AppleColors.systemOrange.withValues(alpha: 0.35), width: 0.7),
                        ),
                        child: Text(
                          inspect?.errorMessage ?? 'Unsupported archive format.',
                          style: TextStyle(color: textPrimary, fontSize: 13, decoration: TextDecoration.none),
                        ),
                      ),
                      const SizedBox(height: 14),
                      CupertinoButton.filled(
                        borderRadius: BorderRadius.circular(14),
                        onPressed: () {
                          final screen = Navigator.of(context).context;
                          Navigator.of(context).pop();
                          FileOperationService.instance.openFile(screen, widget.archiveNode);
                        },
                        child: const Text('Open with External App'),
                      ),
                    ] else ...[
                      // Archive contents preview list (when entries exist)
                      if (inspect != null && inspect.sampleEntries.isNotEmpty && !_needsPassword)
                        Container(
                          constraints: const BoxConstraints(maxHeight: 140),
                          decoration: BoxDecoration(
                            color: cardBg,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                                child: Text(
                                  '${inspect.fileCount} ${inspect.fileCount == 1 ? 'file' : 'files'}'
                                  '${inspect.folderCount > 0 ? ' • ${inspect.folderCount} folders' : ''}'
                                  ' • ${_formatBytes(inspect.totalUncompressedBytes)} uncompressed',
                                  style: TextStyle(
                                    color: textSecondary,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    decoration: TextDecoration.none,
                                  ),
                                ),
                              ),
                              Flexible(
                                child: ListView.separated(
                                  shrinkWrap: true,
                                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 10),
                                  itemCount: inspect.sampleEntries.length,
                                  separatorBuilder: (_, _) => const SizedBox(height: 4),
                                  itemBuilder: (_, idx) {
                                    final e = inspect.sampleEntries[idx];
                                    return Row(
                                      children: [
                                        Icon(
                                          e.isDirectory ? CupertinoIcons.folder_fill : CupertinoIcons.doc_fill,
                                          size: 13,
                                          color: e.isDirectory ? AppleColors.systemBlue : textSecondary,
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            e.name,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              color: textPrimary,
                                              fontSize: 12,
                                              decoration: TextDecoration.none,
                                            ),
                                          ),
                                        ),
                                        if (!e.isDirectory)
                                          Text(
                                            _formatBytes(e.size),
                                            style: TextStyle(
                                              color: textSecondary,
                                              fontSize: 11,
                                              decoration: TextDecoration.none,
                                            ),
                                          ),
                                      ],
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),

                      if (_showPasswordField || _needsPassword) ...[
                        const SizedBox(height: 12),
                        CupertinoTextField(
                          controller: _passwordController,
                          obscureText: true,
                          placeholder: 'Archive password (if encrypted)',
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          style: TextStyle(color: textPrimary, fontSize: 14),
                          decoration: BoxDecoration(
                            color: cardBg,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: _needsPassword ? AppleColors.systemOrange : Colors.transparent,
                              width: 0.8,
                            ),
                          ),
                        ),
                      ],

                      const SizedBox(height: 12),

                      // Destination Selector Card
                      Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: cardBg,
                          borderRadius: BorderRadius.circular(14),
                        ),
                        child: Column(
                          children: [
                            Row(
                              children: [
                                const Icon(CupertinoIcons.folder_fill, color: AppleColors.systemBlue, size: 20),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'UNPACK LOCATION',
                                        style: TextStyle(
                                          color: textSecondary,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 0.4,
                                          decoration: TextDecoration.none,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        _createSubfolder
                                            ? '$_friendlyDestPath/${ArchiveService.suggestFolderName(widget.archiveNode.name)}'
                                            : _friendlyDestPath,
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: textPrimary,
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                          decoration: TextDecoration.none,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                CupertinoButton(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                                  color: AppleColors.systemBlue.withValues(alpha: 0.16),
                                  borderRadius: BorderRadius.circular(10),
                                  onPressed: _pickDestination,
                                  child: const Text(
                                    'Choose...',
                                    style: TextStyle(
                                      color: AppleColors.systemBlue,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const Divider(height: 18),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Expanded(
                                  child: Text(
                                    'Create subfolder (${ArchiveService.suggestFolderName(widget.archiveNode.name)})',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: textPrimary,
                                      fontSize: 13,
                                      decoration: TextDecoration.none,
                                    ),
                                  ),
                                ),
                                CupertinoSwitch(
                                  value: _createSubfolder,
                                  onChanged: (v) => setState(() => _createSubfolder = v),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),

                      if (_errorMessage != null) ...[
                        const SizedBox(height: 10),
                        Text(
                          _errorMessage!,
                          style: const TextStyle(
                            color: AppleColors.systemRed,
                            fontSize: 12,
                            decoration: TextDecoration.none,
                          ),
                        ),
                      ],

                      const SizedBox(height: 16),

                      // Primary Extract Action
                      CupertinoButton.filled(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        borderRadius: BorderRadius.circular(14),
                        onPressed: _startExtract,
                        child: const Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(CupertinoIcons.arrow_down_doc_fill, size: 18, color: Colors.white),
                            SizedBox(width: 8),
                            Text(
                              'Unpack Here',
                              style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.bold),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
