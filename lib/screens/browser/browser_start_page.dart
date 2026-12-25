import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../services/web/browser_store.dart';
import '../../theme/apple_theme.dart';

/// What a new tab shows: a search box, the most visited sites, bookmarks and recent pages.
class BrowserStartPage extends StatefulWidget {
  const BrowserStartPage({super.key, required this.onOpen, required this.onSearch});
  final ValueChanged<String> onOpen;

  /// The search box was tapped: typing happens in the address bar.
  final VoidCallback onSearch;

  @override
  State<BrowserStartPage> createState() => _BrowserStartPageState();
}

class _BrowserStartPageState extends State<BrowserStartPage> {
  List<String> _sites = [];
  List<(String, String)> _bookmarks = [];
  List<(String, String)> _recent = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(BrowserStartPage old) {
    super.didUpdateWidget(old);
    _load();
  }

  Future<void> _load() async {
    final sites = await BrowserStore.mostVisited();
    final bookmarks = await BrowserStore.bookmarks();
    final recent = await BrowserStore.history();
    if (!mounted) return;
    setState(() {
      _sites = sites;
      _bookmarks = bookmarks;
      _recent = recent.take(8).toList();
    });
  }

  static String _siteName(String host) {
    final parts = host.replaceFirst(RegExp(r'^(www|m)\.'), '').split('.');
    final name = parts.first;
    return name.isEmpty ? host : name[0].toUpperCase() + name.substring(1);
  }

  static String _label(String url, String title) => title.isEmpty ? _siteName(Uri.tryParse(url)?.host ?? url) : title;

  Widget _heading(String text) => Padding(
    padding: const EdgeInsets.only(top: 28, bottom: 12),
    child: Text(text, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
  );

  /// Small square tiles, four to a row: the site's icon, or its first letter.
  Widget _tiles(List<(String, String)> entries, Color card) => LayoutBuilder(
    builder: (context, box) => Wrap(
      runSpacing: 16,
      children: [
        for (final (url, label) in entries)
          SizedBox(
            width: box.maxWidth / 4,
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () => widget.onOpen(url),
              child: Column(
                children: [
                  Container(
                    width: 56,
                    height: 56,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(color: card, borderRadius: BorderRadius.circular(14)),
                    child: _icon(url),
                  ),
                  const SizedBox(height: 6),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                  ),
                ],
              ),
            ),
          ),
      ],
    ),
  );

  Widget _icon(String url) {
    final uri = Uri.tryParse(url);
    final host = uri?.host ?? '';
    final letter = Text(
      host.isEmpty ? '?' : _siteName(host)[0],
      style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600, color: AppleColors.systemBlue),
    );
    if (uri == null || host.isEmpty) return letter;
    // Asked of the site itself, so no one else learns which sites are on this page
    return Image.network(
      '${uri.scheme}://$host/favicon.ico',
      width: 28,
      height: 28,
      cacheWidth: 84,
      errorBuilder: (_, _, _) => letter,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final card = dark ? AppleColors.darkCard : AppleColors.lightCard;
    final quiet = dark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    return ClipRect(
      child: CustomPaint(
        painter: _FlightPaths(dark),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 32, 20, 96),
          children: [
            Text(
              'AeroFiles',
              textAlign: TextAlign.center,
              style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.5),
            ),
            const SizedBox(height: 4),
            Text(
              'Browse, then save it to your phone or server',
              textAlign: TextAlign.center,
              style: TextStyle(color: quiet),
            ),
            const SizedBox(height: 24),
            Material(
              color: card,
              elevation: 2,
              borderRadius: BorderRadius.circular(28),
              child: InkWell(
                borderRadius: BorderRadius.circular(28),
                onTap: widget.onSearch,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
                  child: Row(
                    children: [
                      Icon(CupertinoIcons.search, size: 20, color: quiet),
                      const SizedBox(width: 12),
                      Text('Search ${BrowserStore.searchEngine} or type an address', style: TextStyle(color: quiet)),
                    ],
                  ),
                ),
              ),
            ),
            if (_sites.isNotEmpty) ...[
              _heading('Most visited'),
              _tiles([for (final host in _sites) ('https://$host', _siteName(host))], card),
            ],
            if (_bookmarks.isNotEmpty) ...[
              _heading('Bookmarks'),
              _tiles([for (final (url, title) in _bookmarks.take(8)) (url, _label(url, title))], card),
            ],
            if (_recent.isNotEmpty) ...[
              _heading('Recently opened'),
              _tiles([for (final (url, title) in _recent) (url, _label(url, title))], card),
            ],
            const SizedBox(height: 24),
            Text(
              'Play a video and the round button turns blue. YouTube and protected video cannot be saved.',
              textAlign: TextAlign.center,
              style: TextStyle(color: quiet, fontSize: 13),
            ),
          ],
        ),
      ),
    );
  }
}

/// The background: a soft glow with thin arcs, like flight paths.
class _FlightPaths extends CustomPainter {
  _FlightPaths(this.dark);
  final bool dark;

  @override
  void paint(Canvas canvas, Size size) {
    final top = Rect.fromLTWH(0, 0, size.width, size.height * 0.55);
    canvas.drawRect(
      top,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            AppleColors.systemIndigo.withValues(alpha: dark ? 0.28 : 0.16),
            Colors.transparent,
          ],
        ).createShader(top),
    );
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    final centre = Offset(size.width * 0.92, -size.width * 0.12);
    for (var i = 1; i <= 6; i++) {
      line.color = AppleColors.systemBlue.withValues(alpha: (dark ? 0.22 : 0.18) - i * 0.025);
      canvas.drawCircle(centre, size.width * 0.17 * i, line);
    }
  }

  @override
  bool shouldRepaint(_FlightPaths old) => old.dark != dark;
}
