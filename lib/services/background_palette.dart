import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:material_color_utilities/material_color_utilities.dart';

/// 归一化裁切坐标允许将原图缩成固定大小的采样网格，无需解码全尺寸位图。
Future<List<ui.Color>> backgroundPalette(String path, ui.Rect crop) async {
  const side = 128;
  final buffer = await ui.ImmutableBuffer.fromUint8List(
    await File(path).readAsBytes(),
  );
  final codec = await ui.instantiateImageCodecFromBuffer(
    buffer,
    targetWidth: side,
    targetHeight: side,
  );
  final Uint8List rgba;
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final data = await image.toByteData(
        format: ui.ImageByteFormat.rawStraightRgba,
      );
      if (data == null) throw const FormatException('无法读取图片像素');
      rgba = data.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
  final pixels = <int>[];
  for (
    var y = (side * crop.top).round();
    y < (side * crop.bottom).round();
    y++
  ) {
    for (
      var x = (side * crop.left).round();
      x < (side * crop.right).round();
      x++
    ) {
      final i = (y * side + x) * 4;
      if (rgba[i + 3] < 128) continue;
      pixels.add(0xff000000 | rgba[i] << 16 | rgba[i + 1] << 8 | rgba[i + 2]);
    }
  }
  if (pixels.isEmpty) return const [];
  try {
    final colors = await compute(_rank, pixels);
    return colors.map(ui.Color.new).toList(growable: false);
  } catch (error) {
    debugPrint('壁纸取色失败：$error');
    return const [];
  }
}

Future<List<int>> _rank(List<int> pixels) async {
  final clusters = await QuantizerCelebi().quantize(pixels, 32);
  final counts = clusters.colorToCount;
  // Prefer vivid midtones, but require a real patch rather than a stray pixel.
  int? accent;
  double best = double.negativeInfinity;
  for (final entry in counts.entries) {
    if (entry.value < 2 || entry.value * 200 < pixels.length) continue;
    final rgb = [
      for (final shift in [16, 8, 0]) (entry.key >> shift) & 255,
    ]..sort();
    final lightness = (rgb.last + rgb.first) / 2;
    final spread = rgb.last - rgb.first;
    if (spread < 24 || lightness < 35 || lightness > 220) continue;
    final score = spread - .4 * (lightness - 128).abs();
    if (score > best || (score == best && entry.value > counts[accent]!)) {
      best = score;
      accent = entry.key;
    }
  }
  if (accent == null) return const [];
  final ranked = [accent];
  final hue = Hct.fromInt(accent).hue;
  for (final color in Score.score(
    counts,
    desired: 5,
    fallbackColorARGB: accent,
  )) {
    final delta = (Hct.fromInt(color).hue - hue).abs();
    if (delta >= 15 && delta <= 345) ranked.add(color);
    if (ranked.length == 5) break;
  }
  // 单色图没有足够的独立色相，按主色生成明度有区分的同系色。
  final base = Hct.fromInt(ranked.first);
  for (final tone in [45.0, 70.0, 25.0, 90.0]) {
    if (ranked.length >= 3) break;
    if (ranked.any((c) => (Hct.fromInt(c).tone - tone).abs() < 10)) continue;
    ranked.add(Hct.from(base.hue, base.chroma, tone).toInt());
  }
  return ranked;
}
