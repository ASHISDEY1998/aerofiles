import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../models/vfs_node.dart';
import '../../services/file_operation_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/favorite_button.dart';

/// Shows a PDF on this phone, drawn by Android's own PDF renderer.
class PdfViewerScreen extends StatefulWidget {
  final VfsNode node;

  /// The file on its server when [node] is a copy of it on this phone: favorites keep that one.
  final VfsNode? original;

  const PdfViewerScreen({super.key, required this.node, this.original});

  static const _channel = MethodChannel('com.aerofiles.app/storage');

  @override
  State<PdfViewerScreen> createState() => _PdfViewerScreenState();
}

class _PdfViewerScreenState extends State<PdfViewerScreen> {
  int? _id;
  List<Size> _sizes = const [];
  String? _error;
  bool _needsPassword = false;
  int _page = 0;
  final _scroll = ScrollController();

  // The last pages drawn, so scrolling back does not draw them again
  final _cache = <String, Uint8List>{};
  static const _cacheSize = 12;

  @override
  void initState() {
    super.initState();
    _open();
    _scroll.addListener(_trackPage);
  }

  Future<void> _open() async {
    try {
      final result = await PdfViewerScreen._channel.invokeMapMethod<String, Object?>('pdfOpen', {'path': widget.node.path});
      if (!mounted) {
        final id = result?['id'] as int?;
        if (id != null) PdfViewerScreen._channel.invokeMethod('pdfClose', {'id': id});
        return;
      }
      final sizes = [
        for (final s in (result?['sizes'] as List? ?? const []))
          Size(((s as List)[0] as num).toDouble(), (s[1] as num).toDouble()),
      ];
      setState(() {
        _id = result?['id'] as int?;
        _sizes = sizes;
        if (sizes.isEmpty) _error = 'This PDF has no pages.';
      });
    } on PlatformException catch (e) {
      if (mounted) {
        setState(() {
          _needsPassword = e.code == 'PASSWORD';
          _error = _needsPassword
              ? 'This PDF is locked with a password. Open it in another app to enter the password.'
              : 'Could not open this PDF. It may be damaged.';
        });
      }
    }
  }

  @override
  void dispose() {
    final id = _id;
    if (id != null) PdfViewerScreen._channel.invokeMethod('pdfClose', {'id': id});
    _scroll.dispose();
    super.dispose();
  }

  void _trackPage() {
    if (_sizes.isEmpty || !_scroll.hasClients) return;
    final width = MediaQuery.of(context).size.width - 16;
    var offset = _scroll.offset + 100;
    var page = 0;
    for (final s in _sizes) {
      final h = width * s.height / s.width + 8;
      if (offset < h) break;
      offset -= h;
      page++;
    }
    page = page.clamp(0, _sizes.length - 1);
    if (page != _page) setState(() => _page = page);
  }

  Future<Uint8List?> _render(int index, int width) async {
    final key = '$index@$width';
    final cached = _cache.remove(key);
    if (cached != null) return _cache[key] = cached;
    final id = _id;
    if (id == null) return null;
    try {
      final bytes =
          await PdfViewerScreen._channel.invokeMethod<Uint8List>('pdfRender', {'id': id, 'page': index, 'width': width});
      if (bytes == null) return null;
      _cache[key] = bytes;
      while (_cache.length > _cacheSize) {
        _cache.remove(_cache.keys.first);
      }
      return bytes;
    } catch (_) {
      return null;
    }
  }

  void _zoom(int index) {
    Navigator.push(
      context,
      CupertinoPageRoute(
        builder: (_) => _ZoomedPage(
          title: 'Page ${index + 1} of ${_sizes.length}',
          render: (width) => _render(index, width),
          aspect: _sizes[index].width / _sizes[index].height,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dpr = MediaQuery.of(context).devicePixelRatio;
    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : const Color(0xFFE5E5EA),
      appBar: AppBar(
        title: Text(widget.node.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          FavoriteButton(node: widget.original ?? widget.node, color: IconTheme.of(context).color ?? Colors.white),
          IconButton(
            icon: const Icon(CupertinoIcons.arrow_up_right_square),
            tooltip: 'Open with',
            onPressed: () => FileOperationService.instance.openWith(context, widget.node),
          ),
        ],
      ),
      body: _error != null
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(_needsPassword ? CupertinoIcons.lock_fill : CupertinoIcons.doc_text, size: 44),
                    const SizedBox(height: 12),
                    Text(_error!, textAlign: TextAlign.center),
                    const SizedBox(height: 16),
                    CupertinoButton.filled(
                      onPressed: () => FileOperationService.instance.openWith(context, widget.node),
                      child: const Text('Open with…'),
                    ),
                  ],
                ),
              ),
            )
          : _id == null
              ? const Center(child: CupertinoActivityIndicator(radius: 14))
              : Stack(
                  children: [
                    LayoutBuilder(
                      builder: (context, box) {
                        final width = box.maxWidth - 16;
                        final pixels = (width * dpr).round();
                        return ListView.builder(
                          controller: _scroll,
                          padding: const EdgeInsets.fromLTRB(8, 8, 8, 40),
                          itemCount: _sizes.length,
                          itemBuilder: (_, i) => Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: GestureDetector(
                              onDoubleTap: () => _zoom(i),
                              onTap: () => _zoom(i),
                              child: AspectRatio(
                                aspectRatio: _sizes[i].width / _sizes[i].height,
                                child: _PageImage(key: ValueKey('page_$i'), load: () => _render(i, pixels)),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                    Positioned(
                      bottom: 12,
                      left: 0,
                      right: 0,
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.65),
                            borderRadius: BorderRadius.circular(14),
                          ),
                          child: Text(
                            '${_page + 1} / ${_sizes.length}',
                            style: const TextStyle(color: Colors.white, fontSize: 12.5, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
    );
  }
}

class _PageImage extends StatefulWidget {
  final Future<Uint8List?> Function() load;

  const _PageImage({super.key, required this.load});

  @override
  State<_PageImage> createState() => _PageImageState();
}

class _PageImageState extends State<_PageImage> {
  late final Future<Uint8List?> _bytes = widget.load();

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Uint8List?>(
      future: _bytes,
      builder: (_, snap) {
        final bytes = snap.data;
        if (bytes == null) {
          return Container(
            color: Colors.white,
            alignment: Alignment.center,
            child: snap.connectionState == ConnectionState.done
                ? const Icon(CupertinoIcons.exclamationmark_triangle, color: Colors.black38)
                : const CupertinoActivityIndicator(color: Colors.black38),
          );
        }
        return Image.memory(bytes, fit: BoxFit.contain, gaplessPlayback: true);
      },
    );
  }
}

/// One page, drawn sharper, to pinch and zoom.
class _ZoomedPage extends StatelessWidget {
  final String title;
  final Future<Uint8List?> Function(int width) render;
  final double aspect;

  const _ZoomedPage({required this.title, required this.render, required this.aspect});

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // Twice the screen, so zooming in stays sharp
    final width = (media.size.width * media.devicePixelRatio * 2).round();
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(title: Text(title)),
      body: InteractiveViewer(
        minScale: 1,
        maxScale: 6,
        child: Center(
          child: AspectRatio(aspectRatio: aspect, child: _PageImage(load: () => render(width))),
        ),
      ),
    );
  }
}
