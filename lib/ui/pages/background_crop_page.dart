import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';

import '../widgets/cropped_background_image.dart';

import '../../controllers/theme_controller.dart';

/// 背景图裁切页。返回归一化裁切区域，取消时返回 null。
class BackgroundCropPage extends StatefulWidget {
  const BackgroundCropPage({
    super.key,
    required this.imagePath,
    required this.initialCrop,
    this.opacity = 0.15,
    this.blur = 0,
  });

  final String imagePath;
  final double opacity;
  final double blur;
  final BackgroundCrop initialCrop;

  @override
  State<BackgroundCropPage> createState() => _BackgroundCropPageState();
}

class _BackgroundCropPageState extends State<BackgroundCropPage> {
  static const _ratios = <({String label, double? value})>[
    (label: '自由', value: null),
    (label: '9:16', value: 9 / 16),
    (label: '3:4', value: 3 / 4),
    (label: '1:1', value: 1),
    (label: '16:9', value: 16 / 9),
  ];

  ImageInfo? _frame;
  ui.Image? get _image => _frame?.image;
  ImageStream? _stream;
  late final ImageStreamListener _listener;
  bool _failed = false;
  late BackgroundCrop _crop;
  double? _selectedRatio;
  _CropHandle? _activeHandle;
  Rect? _imageRect;

  @override
  void initState() {
    super.initState();
    _crop = widget.initialCrop.normalized();
    _loadImage();
  }

  void _loadImage() {
    final stream = WallpaperSurface.providerFor(
      widget.imagePath,
    ).resolve(ImageConfiguration.empty);
    _stream = stream;
    _listener = ImageStreamListener(
      (info, _) {
        if (!mounted || _stream != stream) {
          info.dispose();
          return;
        }
        _detach();
        setState(() => _frame = info);
      },
      onError: (_, _) {
        if (!mounted || _stream != stream) return;
        _detach();
        setState(() => _failed = true);
      },
    );
    stream.addListener(_listener);
  }

  void _detach() {
    _stream?.removeListener(_listener);
    _stream = null;
  }

  @override
  void dispose() {
    _detach();
    _frame?.dispose();
    super.dispose();
  }

  void _preview() {
    showDialog<void>(
      context: context,
      useSafeArea: false,
      builder: (context) => Dialog.fullscreen(
        child: Stack(
          fit: StackFit.expand,
          children: [
            WallpaperSurface(
              path: widget.imagePath,
              crop: _crop,
              opacity: widget.opacity,
              blur: widget.blur,
            ),
            SafeArea(
              child: Align(
                alignment: Alignment.topLeft,
                child: CloseButton(onPressed: () => Navigator.pop(context)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Rect _calculateImageRect(Size viewport, ui.Image image) {
    const padding = 28.0;
    final available = Size(
      (viewport.width - padding * 2).clamp(1, double.infinity),
      (viewport.height - padding * 2).clamp(1, double.infinity),
    );
    final scale = (available.width / image.width).clamp(
      0.0,
      available.height / image.height,
    );
    final width = image.width * scale;
    final height = image.height * scale;
    return Rect.fromLTWH(
      (viewport.width - width) / 2,
      (viewport.height - height) / 2,
      width,
      height,
    );
  }

  Rect get _cropRect {
    final imageRect = _imageRect;
    if (imageRect == null) return Rect.zero;
    return Rect.fromLTWH(
      imageRect.left + _crop.left * imageRect.width,
      imageRect.top + _crop.top * imageRect.height,
      _crop.width * imageRect.width,
      _crop.height * imageRect.height,
    );
  }

  void _onPanStart(DragStartDetails details) {
    final cropRect = _cropRect;
    final point = details.localPosition;
    const hitSize = 44.0;
    _activeHandle = null;
    for (final handle in _CropHandle.values) {
      if ((_handlePoint(cropRect, handle) - point).distance <= hitSize / 2) {
        _activeHandle = handle;
        break;
      }
    }
    if (_activeHandle == null && cropRect.deflate(8).contains(point)) {
      _activeHandle = _CropHandle.move;
    }
  }

  Offset _handlePoint(Rect rect, _CropHandle handle) {
    return switch (handle) {
      _CropHandle.topLeft => rect.topLeft,
      _CropHandle.topRight => rect.topRight,
      _CropHandle.bottomLeft => rect.bottomLeft,
      _CropHandle.bottomRight => rect.bottomRight,
      _CropHandle.move => rect.center,
    };
  }

  void _onPanUpdate(DragUpdateDetails details) {
    final imageRect = _imageRect;
    if (imageRect == null || _activeHandle == null) return;
    final delta = Offset(
      details.delta.dx / imageRect.width,
      details.delta.dy / imageRect.height,
    );
    setState(() {
      if (_activeHandle == _CropHandle.move) {
        _crop = BackgroundCrop(
          left: _crop.left + delta.dx,
          top: _crop.top + delta.dy,
          width: _crop.width,
          height: _crop.height,
        ).normalized();
      } else {
        _resizeCrop(details.localPosition, imageRect, _activeHandle!);
      }
    });
  }

  void _resizeCrop(Offset localPoint, Rect imageRect, _CropHandle handle) {
    final pointer = Offset(
      ((localPoint.dx - imageRect.left) / imageRect.width).clamp(0.0, 1.0),
      ((localPoint.dy - imageRect.top) / imageRect.height).clamp(0.0, 1.0),
    );
    final movesLeft =
        handle == _CropHandle.topLeft || handle == _CropHandle.bottomLeft;
    final movesTop =
        handle == _CropHandle.topLeft || handle == _CropHandle.topRight;
    final anchorX = movesLeft ? _crop.right : _crop.left;
    final anchorY = movesTop ? _crop.bottom : _crop.top;
    final directionX = movesLeft ? -1.0 : 1.0;
    final directionY = movesTop ? -1.0 : 1.0;
    final availableWidth = movesLeft ? anchorX : 1 - anchorX;
    final availableHeight = movesTop ? anchorY : 1 - anchorY;
    final ratio = _selectedRatio;
    const minimum = 0.08;
    if (availableWidth < minimum || availableHeight < minimum) return;

    double width;
    double height;
    if (ratio == null) {
      width = ((pointer.dx - anchorX) * directionX).clamp(
        minimum,
        availableWidth,
      );
      height = ((pointer.dy - anchorY) * directionY).clamp(
        minimum,
        availableHeight,
      );
    } else {
      final normalizedRatio = ratio / (_image!.width / _image!.height);
      final maxWidth = (availableHeight * normalizedRatio).clamp(
        0.0,
        availableWidth,
      );
      final minWidth = minimum * math.max(1.0, normalizedRatio);
      if (maxWidth < minWidth) return;
      final proposedWidth = (pointer.dx - anchorX) * directionX;
      final proposedHeight = (pointer.dy - anchorY) * directionY;
      width = (proposedWidth + proposedHeight * normalizedRatio) / 2;
      width = width.clamp(minWidth, maxWidth);
      height = width / normalizedRatio;
    }

    final left = movesLeft ? anchorX - width : anchorX;
    final top = movesTop ? anchorY - height : anchorY;
    _crop = BackgroundCrop(
      left: left,
      top: top,
      width: width,
      height: height,
    ).normalized();
  }

  void _applyRatio(double? ratio) {
    final image = _image;
    if (image == null) return;
    setState(() {
      _selectedRatio = ratio;
      if (ratio == null) return;
      final normalizedRatio = ratio / (image.width / image.height);
      final currentArea = _crop.width * _crop.height;
      final maxWidth = normalizedRatio >= 1 ? 1.0 : normalizedRatio;
      final minWidth = .08 * math.max(1.0, normalizedRatio);
      final width = math
          .sqrt(currentArea * normalizedRatio)
          .clamp(math.min(minWidth, maxWidth), maxWidth)
          .toDouble();
      final height = width / normalizedRatio;
      _crop = BackgroundCrop(
        left: _crop.left + (_crop.width - width) / 2,
        top: _crop.top + (_crop.height - height) / 2,
        width: width,
        height: height,
      ).normalized();
    });
  }

  void _reset() {
    setState(() {
      _selectedRatio = null;
      _crop = BackgroundCrop.full;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Scaffold(
      backgroundColor: const Color(0xFF08090C),
      appBar: AppBar(
        backgroundColor: const Color(0xFF08090C),
        foregroundColor: Colors.white,
        title: const Text('裁切背景'),
        actions: [
          IconButton(
            tooltip: "全屏预览",
            onPressed: _image == null ? null : _preview,
            icon: const Icon(Icons.visibility_outlined),
          ),
          IconButton(
            tooltip: '重置',
            onPressed: _reset,
            icon: const Icon(Icons.restart_alt_rounded),
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.icon(
              onPressed: _image == null
                  ? null
                  : () => Navigator.of(context).pop(_crop),
              icon: const Icon(Icons.check_rounded, size: 18),
              label: const Text('应用'),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _failed
                ? const Center(
                    child: Text(
                      "无法读取背景图片，请返回重新选择",
                      style: TextStyle(color: Colors.white70),
                    ),
                  )
                : _image == null
                ? const Center(
                    child: CircularProgressIndicator(color: Colors.white),
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final viewport = Size(
                        constraints.maxWidth,
                        constraints.maxHeight,
                      );
                      _imageRect = _calculateImageRect(viewport, _image!);
                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        dragStartBehavior: DragStartBehavior.down,
                        onPanStart: _onPanStart,
                        onPanUpdate: _onPanUpdate,
                        onPanEnd: (_) => _activeHandle = null,
                        onPanCancel: () => _activeHandle = null,
                        child: CustomPaint(
                          painter: _CropPainter(
                            image: _image!,
                            imageRect: _imageRect!,
                            cropRect: _cropRect,
                            accentColor: colorScheme.primary,
                          ),
                          size: viewport,
                        ),
                      );
                    },
                  ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
              child: SizedBox(
                width: double.infinity,
                child: SegmentedButton<double?>(
                  segments: _ratios
                      .map(
                        (ratio) => ButtonSegment<double?>(
                          value: ratio.value,
                          label: Text(ratio.label),
                        ),
                      )
                      .toList(),
                  selected: {_selectedRatio},
                  showSelectedIcon: false,
                  style: ButtonStyle(
                    foregroundColor: WidgetStateProperty.resolveWith(
                      (states) => states.contains(WidgetState.selected)
                          ? colorScheme.onPrimary
                          : Colors.white70,
                    ),
                    backgroundColor: WidgetStateProperty.resolveWith(
                      (states) => states.contains(WidgetState.selected)
                          ? colorScheme.primary
                          : const Color(0xFF1A1C22),
                    ),
                  ),
                  onSelectionChanged: (selection) =>
                      _applyRatio(selection.first),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

enum _CropHandle { topLeft, topRight, bottomLeft, bottomRight, move }

class _CropPainter extends CustomPainter {
  const _CropPainter({
    required this.image,
    required this.imageRect,
    required this.cropRect,
    required this.accentColor,
  });

  final ui.Image image;
  final Rect imageRect;
  final Rect cropRect;
  final Color accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      imageRect,
      Paint()..filterQuality = FilterQuality.medium,
    );

    final shade = Path()
      ..addRect(Offset.zero & size)
      ..addRect(cropRect)
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(shade, Paint()..color = const Color(0xB3000000));

    final gridPaint = Paint()
      ..color = Colors.white.withValues(alpha: .55)
      ..strokeWidth = 1;
    for (var index = 1; index < 3; index++) {
      final dx = cropRect.left + cropRect.width * index / 3;
      final dy = cropRect.top + cropRect.height * index / 3;
      canvas.drawLine(
        Offset(dx, cropRect.top),
        Offset(dx, cropRect.bottom),
        gridPaint,
      );
      canvas.drawLine(
        Offset(cropRect.left, dy),
        Offset(cropRect.right, dy),
        gridPaint,
      );
    }
    canvas.drawRect(
      cropRect,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );

    final handlePaint = Paint()
      ..color = accentColor
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round;
    const length = 22.0;
    final corners = <(Offset, Offset, Offset)>[
      (cropRect.topLeft, const Offset(1, 0), const Offset(0, 1)),
      (cropRect.topRight, const Offset(-1, 0), const Offset(0, 1)),
      (cropRect.bottomLeft, const Offset(1, 0), const Offset(0, -1)),
      (cropRect.bottomRight, const Offset(-1, 0), const Offset(0, -1)),
    ];
    for (final (corner, horizontal, vertical) in corners) {
      canvas.drawLine(corner, corner + horizontal * length, handlePaint);
      canvas.drawLine(corner, corner + vertical * length, handlePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _CropPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.imageRect != imageRect ||
      oldDelegate.cropRect != cropRect ||
      oldDelegate.accentColor != accentColor;
}
