import 'package:fl_chart/fl_chart.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../../services/folder_tools_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/apple_card.dart';
import '../../models/file_size.dart';

/// Which folders and files in a folder take the most space, as a chart and a list. Folders open
/// one level down.
class FolderSizeScreen extends StatefulWidget {
  final String path;

  /// Replaces the measuring, in tests.
  final Future<List<FolderEntrySize>> Function(String path)? measure;

  const FolderSizeScreen({super.key, required this.path, this.measure});

  static Future<void> open(BuildContext context, String path) =>
      Navigator.of(context).push(CupertinoPageRoute(builder: (_) => FolderSizeScreen(path: path)));

  @override
  State<FolderSizeScreen> createState() => _FolderSizeScreenState();
}

class _FolderSizeScreenState extends State<FolderSizeScreen> {
  List<FolderEntrySize>? _entries;

  /// Slices in the chart; the rest are one "Other" slice.
  static const _slices = 7;
  static const _colors = [
    AppleColors.catVideos,
    AppleColors.catImages,
    AppleColors.catAudio,
    AppleColors.catDocs,
    AppleColors.catApps,
    AppleColors.catOther,
    AppleColors.systemIndigo,
  ];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() => _entries = null);
    final entries = await (widget.measure ?? FolderToolsService.sizesIn)(widget.path);
    if (mounted) setState(() => _entries = entries);
  }

  Color _colorAt(int i) => i < _slices ? _colors[i % _colors.length] : AppleColors.catSystem;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final name = p.basename(widget.path).isEmpty ? widget.path : p.basename(widget.path);
    final entries = _entries;
    return Scaffold(
      backgroundColor: isDark ? AppleColors.pureBlack : AppleColors.lightBackground,
      appBar: AppBar(
        title: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            icon: const Icon(CupertinoIcons.arrow_clockwise),
            tooltip: 'Measure Again',
            onPressed: entries == null ? null : _load,
          ),
        ],
      ),
      body: entries == null
          ? const Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CupertinoActivityIndicator(radius: 14),
                  SizedBox(height: 14),
                  Text('Measuring folders…', style: TextStyle(color: AppleColors.textSecondary)),
                ],
              ),
            )
          : entries.isEmpty
              ? const Center(
                  child: Text('This folder is empty', style: TextStyle(color: AppleColors.textSecondary)),
                )
              : _buildList(entries, isDark),
    );
  }

  Widget _buildList(List<FolderEntrySize> entries, bool isDark) {
    final total = entries.fold<int>(0, (sum, e) => sum + e.bytes);
    final files = entries.fold<int>(0, (sum, e) => sum + e.files);
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    final other = entries.skip(_slices).fold<int>(0, (sum, e) => sum + e.bytes);
    final sections = [
      for (var i = 0; i < entries.length && i < _slices; i++)
        if (entries[i].bytes > 0)
          PieChartSectionData(value: entries[i].bytes.toDouble(), color: _colorAt(i), radius: 26, showTitle: false),
      if (other > 0) PieChartSectionData(value: other.toDouble(), color: AppleColors.catSystem, radius: 26, showTitle: false),
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: [
        AppleCard(
          padding: const EdgeInsets.all(20),
          child: Column(
            children: [
              SizedBox(
                height: 190,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (sections.isNotEmpty)
                      PieChart(
                        key: const ValueKey('folder_size_chart'),
                        PieChartData(sections: sections, centerSpaceRadius: 64, sectionsSpace: 2, startDegreeOffset: -90),
                      ),
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          formatBytes(total, gbDecimals: 1),
                          style: TextStyle(color: primary, fontSize: 22, fontWeight: FontWeight.bold),
                        ),
                        const SizedBox(height: 2),
                        Text('$files ${files == 1 ? 'file' : 'files'}', style: TextStyle(color: secondary, fontSize: 13)),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        AppleCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              for (var i = 0; i < entries.length; i++)
                _buildRow(entries[i], total, _colorAt(i), isDark, showDivider: i < entries.length - 1),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildRow(FolderEntrySize e, int total, Color color, bool isDark, {required bool showDivider}) {
    final share = total <= 0 ? 0.0 : e.bytes / total;
    final primary = isDark ? AppleColors.textPrimary : AppleColors.textPrimaryLight;
    final secondary = isDark ? AppleColors.textSecondary : AppleColors.textSecondaryLight;
    return InkWell(
      onTap: e.isDirectory
          ? () => Navigator.of(context).push(CupertinoPageRoute(
                builder: (_) => FolderSizeScreen(path: e.path, measure: widget.measure),
              ))
          : null,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
        decoration: BoxDecoration(
          border: showDivider
              ? Border(bottom: BorderSide(color: isDark ? AppleColors.borderStroke : AppleColors.lightBorderStroke, width: 0.5))
              : null,
        ),
        child: Row(
          children: [
            Icon(
              e.isDirectory ? CupertinoIcons.folder_fill : CupertinoIcons.doc_fill,
              color: e.isDirectory ? AppleColors.systemBlue : secondary,
              size: 24,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          e.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: primary, fontSize: 15, fontWeight: FontWeight.w500),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(formatBytes(e.bytes, gbDecimals: 1), style: TextStyle(color: primary, fontSize: 14, fontWeight: FontWeight.w600)),
                    ],
                  ),
                  const SizedBox(height: 6),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(3),
                    child: LinearProgressIndicator(
                      value: share,
                      minHeight: 5,
                      color: color,
                      backgroundColor: isDark ? AppleColors.darkTertiary : AppleColors.lightElevated,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '${(share * 100).toStringAsFixed(share < 0.01 && share > 0 ? 1 : 0)}%'
                    '${e.isDirectory ? ' · ${e.files} ${e.files == 1 ? 'file' : 'files'}' : ''}',
                    style: TextStyle(color: secondary, fontSize: 12),
                  ),
                ],
              ),
            ),
            if (e.isDirectory) ...[
              const SizedBox(width: 6),
              Icon(CupertinoIcons.chevron_right, size: 14, color: secondary),
            ],
          ],
        ),
      ),
    );
  }
}
