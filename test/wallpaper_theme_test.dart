import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kgka_music_hl/controllers/theme_controller.dart';
import 'package:kgka_music_hl/services/background_palette.dart';
import 'package:kgka_music_hl/ui/app_theme.dart';
import 'package:kgka_music_hl/ui/widgets/cropped_background_image.dart';
import 'package:shared_preferences/shared_preferences.dart';

double contrast(Color a, Color b) {
  final x = a.computeLuminance() + .05, y = b.computeLuminance() + .05;
  return x > y ? x / y : y / x;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));
  test(
    'classic presets preserve accent and neutral surfaces even with a wallpaper',
    () {
      for (final preset in ThemeController.presetColors) {
        final light = AppTheme.light(
          seedColor: preset.color,
          transparentBackground: true,
        );
        final dark = AppTheme.dark(
          seedColor: preset.color,
          transparentBackground: true,
        );
        expect(light.colorScheme.primary, preset.color);
        expect(light.colorScheme.surface, Colors.white);
        expect(
          dark.colorScheme.primary,
          Color.lerp(preset.color, Colors.white, .18),
        );
        expect(dark.colorScheme.surface, const Color(0xFF0B0C10));
      }
    },
  );
  test('blue wallpaper keeps glass neutral and tabs bright', () {
    final classic = AppTheme.light(transparentBackground: true).colorScheme;
    final dynamicBlue = AppTheme.light(
      seedColor: const Color(0xff003366),
      wallpaperColors: true,
      transparentBackground: true,
    ).colorScheme;
    expect(dynamicBlue.surfaceContainer, classic.surfaceContainer);
    expect(
      dynamicBlue.surfaceContainerHighest,
      classic.surfaceContainerHighest,
    );
    expect(dynamicBlue.outlineVariant, classic.outlineVariant);
    expect(dynamicBlue.primary.b, greaterThan(.75));
    expect(dynamicBlue.primary.computeLuminance(), greaterThan(.15));
    expect(
      contrast(dynamicBlue.primary, Colors.white),
      greaterThanOrEqualTo(4.5),
    );
  });
  test('primary, surface and container text retains AA contrast', () {
    for (final seed in [
      Colors.yellow,
      Colors.purple,
      Colors.black,
      Colors.white,
      Colors.cyan,
    ]) {
      for (final transparent in [true, false]) {
        for (final theme in [
          AppTheme.light(
            seedColor: seed,
            wallpaperColors: true,
            transparentBackground: transparent,
          ),
          AppTheme.dark(
            seedColor: seed,
            wallpaperColors: true,
            transparentBackground: transparent,
          ),
        ]) {
          final s = theme.colorScheme;
          for (final pair in [
            (s.primary, s.onPrimary),
            (s.surface, s.onSurface),
            (s.surface, s.onSurfaceVariant),
            (s.primaryContainer, s.onPrimaryContainer),
            (s.secondary, s.onSecondary),
            (s.tertiary, s.onTertiary),
          ]) {
            expect(contrast(pair.$1, pair.$2), greaterThanOrEqualTo(4.5));
          }
        }
      }
    }
  });
  test(
    'a vivid detail outranks muted sky but isolated noise and gray do not',
    () async {
      final r = ui.PictureRecorder();
      final c = Canvas(r);
      c.drawColor(const Color(0xff839bb0), BlendMode.src);
      c.drawRect(
        const Rect.fromLTWH(0, 0, 4, 128),
        Paint()..color = const Color(0xffed4488),
      );
      c.drawRect(
        const Rect.fromLTWH(64, 0, 64, 128),
        Paint()..color = const Color(0xff999999),
      );
      c.drawRect(
        const Rect.fromLTWH(100, 64, 1, 1),
        Paint()..color = const Color(0xff00ff00),
      );
      final p = r.endRecording();
      final image = await p.toImage(128, 128);
      p.dispose();
      final dir = await Directory.systemTemp.createTemp('accent');
      addTearDown(() => dir.delete(recursive: true));
      final f = File('${dir.path}/accent.png');
      await f.writeAsBytes(
        (await image.toByteData(
          format: ui.ImageByteFormat.png,
        ))!.buffer.asUint8List(),
      );
      image.dispose();
      final colors = await backgroundPalette(
        f.path,
        const Rect.fromLTWH(0, 0, 1, 1),
      );
      expect(colors.first.r, greaterThan(.85));
      expect(colors.first.g, lessThan(.4));
      expect(
        await backgroundPalette(f.path, const Rect.fromLTWH(.5, 0, .5, 1)),
        isEmpty,
      );
    },
  );
  test('cropped PNG gives different leading colors', () async {
    final r = ui.PictureRecorder();
    final c = Canvas(r);
    c.drawColor(const Color(0xffff0000), BlendMode.src);
    c.drawRect(
      const Rect.fromLTWH(128, 0, 128, 128),
      Paint()..color = const Color(0xff0000ff),
    );
    final p = r.endRecording();
    final image = await p.toImage(256, 128);
    p.dispose();
    final dir = await Directory.systemTemp.createTemp('wallpaper');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/test.png');
    await file.writeAsBytes(
      (await image.toByteData(
        format: ui.ImageByteFormat.png,
      ))!.buffer.asUint8List(),
    );
    image.dispose();
    final left = await backgroundPalette(
      file.path,
      const Rect.fromLTWH(0, 0, .5, 1),
    );
    final right = await backgroundPalette(
      file.path,
      const Rect.fromLTWH(.5, 0, .5, 1),
    );
    expect(left.length, inInclusiveRange(3, 5));
    expect(left.first.r, greaterThan(.9));
    expect(right.first.b, greaterThan(.9));
  });
  test('manual color survives follow, late crop and missing file', () async {
    final pending = Completer<List<Color>>();
    final tc = ThemeController(
      analyze: (path, crop) =>
          crop.left == 0 ? pending.future : Future.value([Colors.green]),
    );
    await tc.setSeedColor(Colors.pink);
    await tc.setFollowBackground(true);
    final first = tc.applyBackgroundImage(
      'fake-wallpaper',
      BackgroundCrop.full,
    );
    await tc.setBackgroundCrop(
      const BackgroundCrop(left: .5, top: 0, width: .5, height: 1),
    );
    pending.complete([Colors.orange]);
    await first;
    expect(tc.usingWallpaperColors, isTrue);
    expect(tc.seedColor, Colors.green);
    await tc.setBackgroundEnabled(false);
    expect(tc.usingWallpaperColors, isFalse);
    expect(tc.seedColor, Colors.pink);
    await tc.setBackgroundEnabled(true);
    await tc.setSeedColor(Colors.green);
    expect(tc.followBackground, isFalse);
    final restored = ThemeController();
    await restored.load();
    while (restored.analyzingBackground) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(restored.backgroundError, isTrue);
    expect(restored.backgroundEnabled, isFalse);
    expect(restored.backgroundImagePath, isNull);
    expect(restored.seedColor.toARGB32(), Colors.green.toARGB32());
  });
  test('contrast guard protects text over extreme images', () async {
    for (final theme in [
      AppTheme.dark(transparentBackground: true),
      AppTheme.light(transparentBackground: true),
    ]) {
      final r = ui.PictureRecorder();
      final c = Canvas(r);
      c.drawRect(
        const Rect.fromLTWH(0, 0, 1, 1),
        Paint()
          ..color = (theme.brightness == Brightness.dark
              ? Colors.white
              : Colors.black)
          ..colorFilter = WallpaperSurface.contrastGuard(theme.brightness),
      );
      final p = r.endRecording();
      final img = await p.toImage(1, 1);
      p.dispose();
      final bytes = (await img.toByteData())!;
      img.dispose();
      final bg = Color.fromARGB(
        255,
        bytes.getUint8(0),
        bytes.getUint8(1),
        bytes.getUint8(2),
      );
      expect(
        contrast(theme.colorScheme.onSurface, bg),
        greaterThanOrEqualTo(4.5),
      );
    }
  });
  testWidgets('cover keeps ratio and aligns right half on a portrait screen', (
    tester,
  ) async {
    final image = (await tester.runAsync(
      () => createTestImage(width: 400, height: 200),
    ))!;
    final provider = MemoryImage(
      (await tester.runAsync(
        () => image.toByteData(format: ui.ImageByteFormat.png),
      ))!.buffer.asUint8List(),
    );
    await tester.runAsync(() async {
      final stream = provider.resolve(ImageConfiguration.empty);
      final ready = Completer<void>();
      final listener = ImageStreamListener((info, _) {
        info.dispose();
        ready.complete();
      });
      stream.addListener(listener);
      await ready.future;
      stream.removeListener(listener);
    });
    await tester.pumpWidget(
      Center(
        child: SizedBox(
          width: 100,
          height: 200,
          child: CroppedBackgroundImage(
            imageProvider: provider,
            crop: const BackgroundCrop(left: .5, top: 0, width: .5, height: 1),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final bounds = tester.getRect(find.byType(RawImage));
    expect(bounds.size, const Size(400, 200));
    expect(bounds.center.dx, 300);
    await tester.pumpWidget(const SizedBox());
    image.dispose();
  });
  testWidgets(
    'wide images are fitted without stretching and missing images report once',
    (tester) async {
      final provider =
          WallpaperSurface.providerFor('missing.png') as ResizeImage;
      expect(provider.policy, ResizeImagePolicy.fit);
      var errors = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: WallpaperSurface(
            path: 'missing.png',
            crop: BackgroundCrop.full,
            opacity: .8,
            blur: 0,
            onError: () => errors++,
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
      expect(errors, 1);
    },
  );
}
