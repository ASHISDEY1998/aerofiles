import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import '../../models/storage_info.dart';
import '../../services/image_tools_service.dart';
import '../../services/log_service.dart';
import '../../theme/apple_theme.dart';
import '../../widgets/aero_dialog.dart';
import '../../widgets/aero_toast.dart';

/// Crop shapes: width / height, null for any shape.
enum _CropShape {
  free('Free', null),
  square('1:1', 1),
  r43('4:3', 4 / 3),
  r34('3:4', 3 / 4),
  r169('16:9', 16 / 9),
  r916('9:16', 9 / 16);

  const _CropShape(this.label, this.ratio);
  final String label;
  final double? ratio;
}

/// Rotate, crop, resize, convert and remove the location of a photo. Saves a new file next to it;
/// the photo itself stays as it is.
class ImageToolsScreen extends StatefulWidget {
  final String path;

  const ImageToolsScreen({super.key, required this.path});

  /// Returns the path of the saved photo, if one was saved.
  static Future<String?> open(BuildContext context, String path) {
    if (!ImageToolsService.canEdit(path)) {
      AeroToast.show(context, message: 'This kind of picture cannot be edited', tone: AeroToastTone.warning);
      return Future.value();
    }
    return Navigator.of(context, rootNavigator: true).push<String>(
      CupertinoPageRoute(builder: (_) => ImageToolsScreen(path: path)),
    );
  }

  @override
  State<ImageToolsScreen> createState() => _ImageToolsScreenState();
}

class _ImageToolsScreenState extends State<ImageToolsScreen> {
  int _turns = 0;
  bool _cropping = false;
  _CropShape _shape = _CropShape.free;

  /// Left, top, right, bottom from 0 to 1 of the turned photo.
  Rect _crop = const Rect.fromLTRB(0, 0, 1, 1);
  late ImageFormat _format;
  int _quality = 90;
  int _maxSide = 0;
  bool _removeLocation = true;
  bool _saving = false;
  Size? _imageSize;
  ImageStream? _stream;
  ImageStreamListener? _listener;

  bool get _isHeic {
    final ext = p.extension(widget.path).toLowerCase();
    return ext == '.heic' || ext == '.heif';
  }

  @override
  void initState() {
    super.initState();
    final ext = p.extension(widget.path).toLowerCase();
    // HEIC turns into JPG, which every phone and computer opens
    _format = ext == '.png' ? ImageFormat.png : (ext == '.webp' ? ImageFormat.webp : ImageFormat.jpg);
    _stream = FileImage(File(widget.path)).resolve(ImageConfiguration.empty);
    _listener = ImageStreamListener((info, _) {
      if (mounted) setState(() => _imageSize = Size(info.image.width.toDouble(), info.image.height.toDouble()));
    }, onError: (_, _) {});
    _stream!.addListener(_listener!);
  }

  @override
  void dispose() {
    if (_listener != null) _stream?.removeListener(_listener!);
    super.dispose();
  }

  /// The photo's size as turned.
  Size? get _turnedSize {
    final s = _imageSize;
    if (s == null) return null;
    return _turns.isOdd ? Size(s.height, s.width) : s;
  }

  bool get _hasCrop => _crop != const Rect.fromLTRB(0, 0, 1, 1);

  void _rotate(int by) {
    setState(() {
      _turns = (_turns + by) % 4;
      // A cut-out of the old turn no longer fits
      _crop = const Rect.fromLTRB(0, 0, 1, 1);
      if (_shape.ratio != null) _applyShape(_shape);
    });
  }

  void _applyShape(_CropShape shape) {
    _shape = shape;
    final size = _turnedSize;
    final ratio = shape.ratio;
    if (ratio == null || size == null) return;
    // The largest centered cut-out of this shape
    final photoRatio = size.width / size.height;
    double w = 1, h = 1;
    if (ratio > photoRatio) {
      h = photoRatio / ratio;
    } else {
      w = ratio / photoRatio;
    }
    _crop = Rect.fromLTWH((1 - w) / 2, (1 - h) / 2, w, h);
  }

  ImageEdit get _edit => ImageEdit(
        rotate: _turns * 90,
        crop: _hasCrop ? [_crop.left, _crop.top, _crop.right, _crop.bottom] : null,
        maxSide: _maxSide,
        format: _format,
        quality: _quality,
        removeLocation: _removeLocation,
      );

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final out = await ImageToolsService.save(widget.path, _edit);
      if (!mounted) return;
      setState(() => _saving = false);
      final size = File(out).lengthSync();
      await showCupertinoModalPopup<void>(
        context: context,
        builder: (ctx) => AeroActionSheet(
          title: Text('Saved as "${p.basename(out)}"', maxLines: 2, overflow: TextOverflow.ellipsis),
          message: Text('${StorageInfo.formatBytes(size)} · The original photo is unchanged'),
          closeLabel: 'Done',
          actions: [
            AeroSheetAction(
              icon: CupertinoIcons.share,
              label: 'Share',
              onPressed: () {
                Navigator.pop(ctx);
                SharePlus.instance.share(ShareParams(files: [XFile(out)]));
              },
            ),
          ],
        ),
      );
      if (mounted) Navigator.of(context).pop(out);
    } catch (e) {
      LogService.instance.warn('IMAGE', 'Edit failed: $e');
      if (!mounted) return;
      setState(() => _saving = false);
      AeroToast.show(context, message: 'Could not save the photo. ${_reason(e)}', tone: AeroToastTone.error);
    }
  }

  Future<void> _shareWithoutLocation() async {
    try {
      final copy = await ImageToolsService.copyWithoutLocation(widget.path);
      await SharePlus.instance.share(ShareParams(files: [XFile(copy)]));
    } catch (e) {
      if (mounted) {
        AeroToast.show(context, message: 'Could not share the photo. ${_reason(e)}', tone: AeroToastTone.error);
      }
    }
  }

  static String _reason(Object e) => e.toString().replaceFirst('Exception: ', '');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Edit Photo'),
        actions: [
          IconButton(
            key: const ValueKey('share_no_location'),
            icon: const Icon(CupertinoIcons.location_slash),
            tooltip: 'Share Without Location',
            onPressed: _saving ? null : _shareWithoutLocation,
          ),
          TextButton(
            key: const ValueKey('image_save'),
            onPressed: _saving ? null : _save,
            child: _saving
                ? const CupertinoActivityIndicator(color: Colors.white)
                : const Text(
                    'Save',
                    style: TextStyle(color: AppleColors.systemBlue, fontWeight: FontWeight.w600, fontSize: 16),
                  ),
          ),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            Expanded(child: _buildPreview()),
            _buildTools(),
          ],
        ),
      ),
    );
  }

  Widget _buildPreview() {
    return LayoutBuilder(builder: (context, box) {
      final size = _turnedSize;
      final image = RotatedBox(
        quarterTurns: _turns,
        child: Image.file(File(widget.path), fit: BoxFit.contain, gaplessPlayback: true),
      );
      if (size == null) {
        return Padding(padding: const EdgeInsets.all(16), child: Center(child: image));
      }
      final avail = Size(box.maxWidth - 32, box.maxHeight - 32);
      final scale = math.min(avail.width / size.width, avail.height / size.height);
      final shown = Size(size.width * scale, size.height * scale);
      return Center(
        child: SizedBox(
          width: shown.width,
          height: shown.height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              image,
              if (_cropping || _hasCrop)
                _CropOverlay(
                  crop: _crop,
                  editable: _cropping,
                  ratio: _shape.ratio == null ? null : _shape.ratio! * size.height / size.width,
                  onChanged: (r) => setState(() => _crop = r),
                ),
            ],
          ),
        ),
      );
    });
  }

  Widget _chip(String label, bool selected, VoidCallback onTap, {Key? key}) {
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: GestureDetector(
        key: key,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          decoration: BoxDecoration(
            color: selected ? AppleColors.systemBlue : AppleColors.darkElevated,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: Colors.white,
              fontSize: 13,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }

  Widget _toolButton(IconData icon, String label, VoidCallback onTap, {bool selected = false, Key? key}) {
    return CupertinoButton(
      key: key,
      padding: EdgeInsets.zero,
      onPressed: _saving ? null : onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, color: selected ? AppleColors.systemBlue : Colors.white, size: 24),
          const SizedBox(height: 4),
          Text(label, style: TextStyle(color: selected ? AppleColors.systemBlue : Colors.white70, fontSize: 11)),
        ],
      ),
    );
  }

  Widget _buildTools() {
    const labelStyle = TextStyle(color: Colors.white70, fontSize: 13);
    return Container(
      color: AppleColors.darkCard,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _toolButton(CupertinoIcons.rotate_left, 'Rotate Left', () => _rotate(3), key: const ValueKey('rotate_left')),
              _toolButton(CupertinoIcons.rotate_right, 'Rotate Right', () => _rotate(1), key: const ValueKey('rotate_right')),
              _toolButton(
                CupertinoIcons.crop,
                _cropping ? 'Done' : 'Crop',
                () => setState(() => _cropping = !_cropping),
                selected: _cropping,
                key: const ValueKey('crop_toggle'),
              ),
              _toolButton(
                CupertinoIcons.arrow_counterclockwise,
                'Reset',
                () => setState(() {
                  _turns = 0;
                  _crop = const Rect.fromLTRB(0, 0, 1, 1);
                  _shape = _CropShape.free;
                }),
              ),
            ],
          ),
          if (_cropping) ...[
            const SizedBox(height: 12),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  for (final shape in _CropShape.values)
                    _chip(shape.label, _shape == shape, () => setState(() {
                          _shape = shape;
                          if (shape.ratio == null) return;
                          _applyShape(shape);
                        })),
                ],
              ),
            ),
          ] else ...[
            const SizedBox(height: 12),
            Row(
              children: [
                const SizedBox(width: 72, child: Text('Format', style: labelStyle)),
                for (final f in ImageFormat.values)
                  _chip(f.label, _format == f, () => setState(() => _format = f), key: ValueKey('format_${f.name}')),
              ],
            ),
            const SizedBox(height: 10),
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  const SizedBox(width: 72, child: Text('Size', style: labelStyle)),
                  for (final option in const [(0, 'Original'), (3840, '4K'), (2048, '2048 px'), (1280, '1280 px')])
                    _chip(option.$2, _maxSide == option.$1, () => setState(() => _maxSide = option.$1)),
                ],
              ),
            ),
            if (_format != ImageFormat.png)
              Row(
                children: [
                  const SizedBox(width: 72, child: Text('Quality', style: labelStyle)),
                  Expanded(
                    child: CupertinoSlider(
                      value: _quality.toDouble(),
                      min: 40,
                      max: 100,
                      divisions: 12,
                      activeColor: AppleColors.systemBlue,
                      onChanged: (v) => setState(() => _quality = v.round()),
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: Text('$_quality%', textAlign: TextAlign.end, style: const TextStyle(color: Colors.white)),
                  ),
                ],
              ),
            Row(
              children: [
                const Icon(CupertinoIcons.location_slash, color: Colors.white70, size: 18),
                const SizedBox(width: 8),
                const Expanded(child: Text('Remove location', style: TextStyle(color: Colors.white, fontSize: 15))),
                CupertinoSwitch(
                  key: const ValueKey('remove_location_switch'),
                  value: _removeLocation,
                  activeTrackColor: AppleColors.systemBlue,
                  onChanged: (v) => setState(() => _removeLocation = v),
                ),
              ],
            ),
            if (_isHeic)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text(
                  'HEIC photos are saved as JPG, which opens everywhere',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// The cut-out over the photo: drag a corner to resize, inside to move.
class _CropOverlay extends StatefulWidget {
  final Rect crop;
  final bool editable;

  /// Width / height of the cut-out in its 0-1 units, or null for any shape.
  final double? ratio;
  final ValueChanged<Rect> onChanged;

  const _CropOverlay({required this.crop, required this.editable, required this.ratio, required this.onChanged});

  @override
  State<_CropOverlay> createState() => _CropOverlayState();
}

class _CropOverlayState extends State<_CropOverlay> {
  /// 0-3: a corner (top left, top right, bottom right, bottom left), 4: the whole cut-out.
  int? _dragging;
  static const _minSide = 0.08;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final size = Size(box.maxWidth, box.maxHeight);
      return GestureDetector(
        behavior: HitTestBehavior.opaque,
        onPanStart: widget.editable ? (d) => _dragging = _hit(d.localPosition, size) : null,
        onPanUpdate: widget.editable ? (d) => _drag(d.delta, size) : null,
        onPanEnd: widget.editable ? (_) => _dragging = null : null,
        child: CustomPaint(
          size: size,
          painter: _CropPainter(widget.crop, widget.editable),
        ),
      );
    });
  }

  int? _hit(Offset at, Size size) {
    final r = Rect.fromLTRB(
      widget.crop.left * size.width,
      widget.crop.top * size.height,
      widget.crop.right * size.width,
      widget.crop.bottom * size.height,
    );
    final corners = [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft];
    for (var i = 0; i < 4; i++) {
      if ((corners[i] - at).distance < 32) return i;
    }
    return r.contains(at) ? 4 : null;
  }

  void _drag(Offset delta, Size size) {
    final which = _dragging;
    if (which == null) return;
    final dx = delta.dx / size.width;
    final dy = delta.dy / size.height;
    var c = widget.crop;
    if (which == 4) {
      final x = (c.left + dx).clamp(0.0, 1 - c.width);
      final y = (c.top + dy).clamp(0.0, 1 - c.height);
      widget.onChanged(Rect.fromLTWH(x, y, c.width, c.height));
      return;
    }
    var l = c.left, t = c.top, r = c.right, b = c.bottom;
    if (which == 0 || which == 3) l = (l + dx).clamp(0.0, r - _minSide);
    if (which == 1 || which == 2) r = (r + dx).clamp(l + _minSide, 1.0);
    if (which == 0 || which == 1) t = (t + dy).clamp(0.0, b - _minSide);
    if (which == 2 || which == 3) b = (b + dy).clamp(t + _minSide, 1.0);
    final ratio = widget.ratio;
    if (ratio != null) {
      // Keep the shape: the height follows the width, from the corner held still
      var w = r - l;
      var h = w / ratio;
      final top = which == 0 || which == 1;
      final maxH = top ? b : 1 - t;
      if (h > maxH) {
        h = maxH;
        w = h * ratio;
      }
      if (which == 0 || which == 3) {
        l = r - w;
      } else {
        r = l + w;
      }
      if (top) {
        t = b - h;
      } else {
        b = t + h;
      }
      if (w < _minSide || h < _minSide) return;
    }
    c = Rect.fromLTRB(l, t, r, b);
    widget.onChanged(c);
  }
}

class _CropPainter extends CustomPainter {
  final Rect crop;
  final bool editable;

  _CropPainter(this.crop, this.editable);

  @override
  void paint(Canvas canvas, Size size) {
    final r = Rect.fromLTRB(crop.left * size.width, crop.top * size.height, crop.right * size.width, crop.bottom * size.height);
    final shade = Paint()..color = Colors.black.withValues(alpha: editable ? 0.55 : 0.7);
    final outside = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addRect(r);
    canvas.drawPath(outside, shade);
    canvas.drawRect(r, Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5);
    if (!editable) return;
    // Thirds, and the corner handles
    final thin = Paint()
      ..color = Colors.white38
      ..strokeWidth = 0.7;
    for (var i = 1; i < 3; i++) {
      canvas.drawLine(Offset(r.left + r.width * i / 3, r.top), Offset(r.left + r.width * i / 3, r.bottom), thin);
      canvas.drawLine(Offset(r.left, r.top + r.height * i / 3), Offset(r.right, r.top + r.height * i / 3), thin);
    }
    final handle = Paint()
      ..color = Colors.white
      ..strokeWidth = 4
      ..strokeCap = StrokeCap.round;
    const len = 18.0;
    for (final (corner, sx, sy) in [
      (r.topLeft, 1.0, 1.0),
      (r.topRight, -1.0, 1.0),
      (r.bottomRight, -1.0, -1.0),
      (r.bottomLeft, 1.0, -1.0),
    ]) {
      canvas.drawLine(corner, corner + Offset(len * sx, 0), handle);
      canvas.drawLine(corner, corner + Offset(0, len * sy), handle);
    }
  }

  @override
  bool shouldRepaint(_CropPainter old) => old.crop != crop || old.editable != editable;
}
