import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../controllers/theme_controller.dart';

/// 按归一化裁切区域绘制背景图，并始终保持原始宽高比。
class CroppedBackgroundImage extends StatefulWidget {
  const CroppedBackgroundImage({
    super.key,
    required this.imageProvider,
    required this.crop,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.medium,
  });

  final ImageProvider<Object> imageProvider;
  final BackgroundCrop crop;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  State<CroppedBackgroundImage> createState() => _CroppedBackgroundImageState();
}

class _CroppedBackgroundImageState extends State<CroppedBackgroundImage> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ui.Image? _image;
  Object? _error;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveImage();
  }

  @override
  void didUpdateWidget(covariant CroppedBackgroundImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.imageProvider != widget.imageProvider) {
      _resolveImage();
    }
  }

  void _resolveImage() {
    final oldStream = _stream;
    final oldListener = _listener;
    if (oldStream != null && oldListener != null) {
      oldStream.removeListener(oldListener);
    }

    final stream = widget.imageProvider.resolve(
      createLocalImageConfiguration(context),
    );
    final listener = ImageStreamListener(
      (info, _) {
        if (!mounted) {
          info.dispose();
          return;
        }
        setState(() {
          _image = info.image;
          _error = null;
        });
      },
      onError: (error, _) {
        if (mounted) setState(() => _error = error);
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  @override
  void dispose() {
    final stream = _stream;
    final listener = _listener;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _image;
    if (image == null) {
      return _error == null ? const SizedBox.shrink() : const SizedBox.shrink();
    }
    return CustomPaint(
      painter: _CroppedBackgroundPainter(
        image: image,
        crop: widget.crop,
        fit: widget.fit,
        filterQuality: widget.filterQuality,
      ),
      size: Size.infinite,
    );
  }
}

class _CroppedBackgroundPainter extends CustomPainter {
  const _CroppedBackgroundPainter({
    required this.image,
    required this.crop,
    required this.fit,
    required this.filterQuality,
  });

  final ui.Image image;
  final BackgroundCrop crop;
  final BoxFit fit;
  final FilterQuality filterQuality;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final imageWidth = image.width.toDouble();
    final imageHeight = image.height.toDouble();
    final source = Rect.fromLTWH(
      crop.left * imageWidth,
      crop.top * imageHeight,
      crop.width * imageWidth,
      crop.height * imageHeight,
    );
    final sourceAspect = source.width / source.height;
    final targetAspect = size.width / size.height;

    late final Rect destination;
    if (fit == BoxFit.contain) {
      final scale = (size.width / source.width).clamp(
        0.0,
        size.height / source.height,
      );
      final width = source.width * scale;
      final height = source.height * scale;
      destination = Rect.fromLTWH(
        (size.width - width) / 2,
        (size.height - height) / 2,
        width,
        height,
      );
    } else {
      final scale = targetAspect > sourceAspect
          ? size.width / source.width
          : size.height / source.height;
      final width = source.width * scale;
      final height = source.height * scale;
      destination = Rect.fromLTWH(
        (size.width - width) / 2,
        (size.height - height) / 2,
        width,
        height,
      );
    }

    canvas.drawImageRect(
      image,
      source,
      destination,
      Paint()..filterQuality = filterQuality,
    );
  }

  @override
  bool shouldRepaint(covariant _CroppedBackgroundPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.crop != crop ||
      oldDelegate.fit != fit ||
      oldDelegate.filterQuality != filterQuality;
}
