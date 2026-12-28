import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import '../../controllers/theme_controller.dart';

/// 统一设置预览、裁切预览和全局壁纸的解码、裁切与叠色。
class WallpaperSurface extends StatelessWidget {
  const WallpaperSurface({
    super.key,
    required this.path,
    required this.crop,
    required this.opacity,
    required this.blur,
    this.onError,
  });
  final String path;
  final BackgroundCrop crop;
  final double opacity;
  final double blur;
  final VoidCallback? onError;

  static ImageProvider<Object> providerFor(String path) => ResizeImage(
    FileImage(File(path)),
    width: 3072,
    height: 3072,
    policy: ResizeImagePolicy.fit,
  );

  // Limit only extreme channels after compositing, not the visibility slider.
  static ColorFilter contrastGuard(Brightness brightness) =>
      brightness == Brightness.dark
      ? const ColorFilter.mode(Color(0xFF696969), BlendMode.darken)
      : const ColorFilter.mode(Color(0xFF888888), BlendMode.lighten);

  @override
  Widget build(BuildContext context) {
    final base = Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF06070A)
        : Colors.white;
    return RepaintBoundary(
      child: ColorFiltered(
        colorFilter: contrastGuard(Theme.of(context).brightness),
        child: ColoredBox(
          color: base,
          child: Stack(
            fit: StackFit.expand,
            children: [
              ClipRect(
                child: ImageFiltered(
                  enabled: blur > 0,
                  imageFilter: ui.ImageFilter.blur(
                    sigmaX: blur,
                    sigmaY: blur,
                    tileMode: TileMode.clamp,
                  ),
                  child: CroppedBackgroundImage(
                    imageProvider: providerFor(path),
                    crop: crop,
                    onError: onError,
                  ),
                ),
              ),
              ColoredBox(
                color: base.withValues(alpha: 1 - opacity.clamp(0.0, 1.0)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 使用 Image 管理流监听与帧句柄，先按原图比例裁切，再等比适配目标。
class CroppedBackgroundImage extends StatelessWidget {
  const CroppedBackgroundImage({
    super.key,
    required this.imageProvider,
    required this.crop,
    this.fit = BoxFit.cover,
    this.filterQuality = FilterQuality.medium,
    this.onError,
  });
  final ImageProvider<Object> imageProvider;
  final BackgroundCrop crop;
  final BoxFit fit;
  final FilterQuality filterQuality;
  final VoidCallback? onError;

  @override
  Widget build(BuildContext context) {
    final area = crop.normalized();
    double align(double start, double extent) =>
        extent == 1 ? 0 : 2 * start / (1 - extent) - 1;
    return FittedBox(
      fit: fit,
      clipBehavior: Clip.hardEdge,
      child: ClipRect(
        child: Align(
          alignment: Alignment(
            align(area.left, area.width),
            align(area.top, area.height),
          ),
          widthFactor: area.width,
          heightFactor: area.height,
          child: Image(
            key: ValueKey(imageProvider),
            image: imageProvider,
            filterQuality: filterQuality,
            errorBuilder: (context, error, stack) =>
                _LoadFailure(onError: onError),
          ),
        ),
      ),
    );
  }
}

class _LoadFailure extends StatefulWidget {
  const _LoadFailure({this.onError});
  final VoidCallback? onError;
  @override
  State<_LoadFailure> createState() => _LoadFailureState();
}

class _LoadFailureState extends State<_LoadFailure> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onError?.call();
    });
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
