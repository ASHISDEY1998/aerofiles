import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../services/web/download_service.dart';
import 'downloads_screen.dart' show sizeText;

/// The user's choice. [elsewhere]: they want to pick a folder or a server first.
typedef QualityPick = ({VideoChoice video, String name, bool elsewhere});

/// Every quality of the video with its size, its name, and Download.
class QualitySheet extends StatefulWidget {
  const QualitySheet({super.key, required this.videos, required this.name});
  final List<VideoChoice> videos; // best first
  final String name;

  @override
  State<QualitySheet> createState() => _QualitySheetState();
}

class _QualitySheetState extends State<QualitySheet> {
  late final _name = TextEditingController(text: widget.name);
  final _focus = FocusNode();
  int _selected = 0;

  @override
  void dispose() {
    _name.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _done({bool elsewhere = false}) {
    final name = _name.text.trim();
    Navigator.pop<QualityPick>(context, (
      video: widget.videos[_selected],
      name: name.isEmpty ? widget.name : name,
      elsewhere: elsewhere,
    ));
  }

  static String _size(VideoChoice v) => v.size <= 0 ? 'Size unknown' : '${v.hls ? '~' : ''}${sizeText(v.size)}';

  static String _time(double seconds) {
    final s = seconds.round();
    final minutes = '${(s ~/ 60) % 60}'.padLeft(s >= 3600 ? 2 : 1, '0');
    final rest = '${s % 60}'.padLeft(2, '0');
    return s >= 3600 ? '${s ~/ 3600}:$minutes:$rest' : '$minutes:$rest';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final seconds = widget.videos.first.seconds;
    final picked = widget.videos[_selected];
    // A sheet of the usual kind: what it is, one row per quality, one main button at the bottom
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: TextField(
                controller: _name,
                focusNode: _focus,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: seconds > 0 ? 'Name · ${_time(seconds)}' : 'Name',
                  border: const OutlineInputBorder(),
                  prefixIcon: const Icon(CupertinoIcons.film),
                  suffixIcon: IconButton(
                    tooltip: 'Rename',
                    icon: const Icon(CupertinoIcons.pencil),
                    onPressed: _focus.requestFocus,
                  ),
                ),
              ),
            ),
            Flexible(
              child: RadioGroup<int>(
                groupValue: _selected,
                onChanged: (i) => setState(() => _selected = i ?? 0),
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (var i = 0; i < widget.videos.length; i++)
                      RadioListTile<int>(
                        value: i,
                        title: Text(widget.videos[i].label),
                        secondary: Text(_size(widget.videos[i]), style: theme.textTheme.bodyMedium),
                      ),
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: SizedBox(
                width: double.infinity,
                height: 48,
                child: FilledButton.icon(
                  onPressed: _done,
                  icon: const Icon(CupertinoIcons.arrow_down_to_line, size: 18),
                  label: Text(picked.size > 0 ? 'Download · ${_size(picked)}' : 'Download'),
                ),
              ),
            ),
            TextButton(onPressed: () => _done(elsewhere: true), child: const Text('Save to another folder or server')),
            const SizedBox(height: 4),
          ],
        ),
      ),
    );
  }
}
