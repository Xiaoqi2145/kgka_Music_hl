import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../services/background_palette.dart';

/// 背景图上的归一化裁切区域。
///
/// 使用比例坐标而非像素坐标，窗口旋转或尺寸变化后仍然有效。
class BackgroundCrop {
  const BackgroundCrop({
    required this.left,
    required this.top,
    required this.width,
    required this.height,
  });

  static const full = BackgroundCrop(left: 0, top: 0, width: 1, height: 1);

  final double left;
  final double top;
  final double width;
  final double height;

  double get right => left + width;
  double get bottom => top + height;

  BackgroundCrop normalized() {
    final normalizedWidth = width.clamp(0.05, 1.0);
    final normalizedHeight = height.clamp(0.05, 1.0);
    return BackgroundCrop(
      left: left.clamp(0.0, 1.0 - normalizedWidth),
      top: top.clamp(0.0, 1.0 - normalizedHeight),
      width: normalizedWidth,
      height: normalizedHeight,
    );
  }

  List<double> toJson() => [left, top, width, height];

  static BackgroundCrop? fromJson(Object? value) {
    if (value is! List || value.length != 4) return null;
    final values = <double>[];
    for (final item in value) {
      final parsed = item is num ? item.toDouble() : double.tryParse('$item');
      if (parsed == null) return null;
      values.add(parsed);
    }
    if (values.any((item) => item.isNaN || item.isInfinite)) return null;
    return BackgroundCrop(
      left: values[0],
      top: values[1],
      width: values[2],
      height: values[3],
    ).normalized();
  }

  @override
  bool operator ==(Object other) =>
      other is BackgroundCrop &&
      other.left == left &&
      other.top == top &&
      other.width == width &&
      other.height == height;

  @override
  int get hashCode => Object.hash(left, top, width, height);
}

/// 全局个性化设置控制器。
///
/// 管理：
/// - 全局种子色（影响配色方案）
/// - 自定义全局背景图（开关 + 图片路径 + 透明度）
///
/// 通过 SharedPreferences 持久化，通过 ChangeNotifier 驱动 UI 重建。
class ThemeController extends ChangeNotifier {
  ThemeController({
    Future<List<Color>> Function(String, Rect) analyze = backgroundPalette,
  }) : _analyze = analyze {
    _instance = this;
  }

  final Future<List<Color>> Function(String, Rect) _analyze;
  int _generation = 0;
  bool _disposed = false;
  bool _followBackground = false;
  bool _backgroundError = false;
  bool _analyzingBackground = false;
  List<Color> _suggestedColors = const [];
  static const _followKey = 'theme.follow_background';

  static ThemeController? _instance;
  static ThemeController get instance => _instance!;

  // ===== SharedPreferences keys =====
  static const _seedColorKey = 'theme.seed_color';
  static const _bgEnabledKey = 'theme.bg_enabled';
  static const _bgImagePathKey = 'theme.bg_image_path';
  static const _bgOpacityKey = 'theme.bg_opacity';
  static const _bgCropKey = 'theme.bg_crop';
  static const _bgBlurKey = 'theme.bg_blur';
  static const _landscapeEnabledKey = 'theme.landscape_enabled';

  /// 预设种子色列表。
  static const presetColors = <_PresetColor>[
    _PresetColor(name: '经典蓝', color: Color(0xFF1478FF)),
    _PresetColor(name: '酷狗红', color: Color(0xFFFF2D55)),
    _PresetColor(name: '清新绿', color: Color(0xFF24C768)),
    _PresetColor(name: '优雅紫', color: Color(0xFF8B5CF6)),
    _PresetColor(name: '暖阳橙', color: Color(0xFFF59E0B)),
    _PresetColor(name: '樱花粉', color: Color(0xFFEC4899)),
    _PresetColor(name: '天际青', color: Color(0xFF06B6D4)),
    _PresetColor(name: '石墨灰', color: Color(0xFF64748B)),
  ];

  Color _seedColor = const Color(0xFF1478FF);
  bool _backgroundEnabled = false;
  String? _backgroundImagePath;
  double _backgroundOpacity = 0.15;
  BackgroundCrop _backgroundCrop = BackgroundCrop.full;
  double _backgroundBlur = 0;
  bool _landscapeEnabled = false;

  bool? _lastAppliedIsTablet;
  bool? _lastAppliedLandscapeEnabled;

  bool get usingWallpaperColors =>
      _followBackground && _backgroundEnabled && _suggestedColors.isNotEmpty;
  Color get seedColor =>
      usingWallpaperColors ? _suggestedColors.first : _seedColor;
  List<Color> get suggestedColors => _suggestedColors;
  bool get followBackground => _followBackground;
  bool get analyzingBackground => _analyzingBackground;
  bool get backgroundError => _backgroundError;
  bool get backgroundEnabled => _backgroundEnabled;
  String? get backgroundImagePath => _backgroundImagePath;
  double get backgroundOpacity => _backgroundOpacity;
  BackgroundCrop get backgroundCrop => _backgroundCrop;
  double get backgroundBlur => _backgroundBlur;
  bool get landscapeEnabled => _landscapeEnabled;

  /// 是否使用了非默认种子色。
  bool get hasCustomSeedColor => seedColor != const Color(0xFF1478FF);

  /// 加载持久化设置。
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    if (_disposed) return;
    _followBackground = prefs.getBool(_followKey) ?? false;
    final colorValue = prefs.getInt(_seedColorKey);
    if (colorValue != null) {
      _seedColor = Color(colorValue);
    }
    _backgroundEnabled = prefs.getBool(_bgEnabledKey) ?? false;
    _backgroundImagePath = prefs.getString(_bgImagePathKey);
    if (_backgroundImagePath == null) _backgroundEnabled = false;
    _landscapeEnabled = prefs.getBool(_landscapeEnabledKey) ?? false;
    final opacity = prefs.getDouble(_bgOpacityKey);
    if (opacity != null) {
      _backgroundOpacity = opacity.clamp(0.0, 0.8);
    }
    _backgroundCrop =
        BackgroundCrop.fromJson(prefs.getStringList(_bgCropKey)) ??
        BackgroundCrop.full;
    _backgroundBlur = (prefs.getDouble(_bgBlurKey) ?? 0).clamp(0.0, 24.0);
    unawaited(_refreshPalette());
  }

  Future<void> _refreshPalette({bool failed = false}) async {
    final generation = ++_generation;
    final path = _backgroundImagePath;
    final crop = _backgroundCrop;
    _backgroundError = failed;
    _suggestedColors = const [];
    _analyzingBackground = path != null;
    notifyListeners();
    if (path == null) return;
    try {
      final colors = await _analyze(
        path,
        Rect.fromLTWH(crop.left, crop.top, crop.width, crop.height),
      );
      if (generation != _generation) return;
      _suggestedColors = List.unmodifiable(colors);
    } catch (_) {
      if (generation == _generation) await backgroundFailed(path);
      return;
    }
    _analyzingBackground = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _generation++;
    super.dispose();
  }

  Future<void> setFollowBackground(bool value) async {
    if (_followBackground == value) return;
    _followBackground = value;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_followKey, _followBackground);
  }

  /// 手动色独立持久化，取色任务只更新推荐列表。
  Future<void> setSeedColor(Color color) async {
    if (_seedColor == color && !_followBackground) return;
    _followBackground = false;
    _seedColor = color;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.setInt(_seedColorKey, _seedColor.toARGB32()),
      prefs.setBool(_followKey, _followBackground),
    ]);
  }

  /// 开启/关闭自定义背景图。
  Future<void> setBackgroundEnabled(bool enabled) async {
    if (_backgroundEnabled == enabled) return;
    _backgroundEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bgEnabledKey, enabled);
    notifyListeners();
  }

  /// 开启/关闭横屏模式。
  Future<void> setLandscapeEnabled(bool enabled, bool isTablet) async {
    if (_landscapeEnabled == enabled) return;
    _landscapeEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_landscapeEnabledKey, enabled);
    applyOrientations(isTablet);
    notifyListeners();
  }

  /// 动态应用屏幕方向锁定/解锁。
  void applyOrientations(bool isTablet) {
    if (_lastAppliedIsTablet == isTablet &&
        _lastAppliedLandscapeEnabled == _landscapeEnabled) {
      return;
    }
    _lastAppliedIsTablet = isTablet;
    _lastAppliedLandscapeEnabled = _landscapeEnabled;

    if (isTablet) {
      // Large Android screens (API 36+) must not be orientation-locked.
      // Clearing the preference also keeps rotation from racing layout/insets.
      SystemChrome.setPreferredOrientations(const []);
    } else if (_landscapeEnabled) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.portraitDown,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    }
  }

  /// 设置背景图路径（null 表示清除）。
  Future<void> setBackgroundImagePath(String? path) => _updateBackground(
    path,
    BackgroundCrop.full,
    enabled: path != null && _backgroundEnabled,
  );

  /// 设置背景透明度（0.0 ~ 0.8，值越大背景越明显）。
  Future<void> setBackgroundOpacity(double opacity) async {
    _backgroundOpacity = opacity.clamp(0.0, 0.8);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_bgOpacityKey, _backgroundOpacity);
    notifyListeners();
  }

  /// 设置背景图裁切区域。
  Future<void> setBackgroundCrop(BackgroundCrop crop) async {
    final normalized = crop.normalized();
    if (_backgroundCrop == normalized) return;
    await _updateBackground(
      _backgroundImagePath,
      normalized,
      enabled: _backgroundEnabled,
    );
  }

  /// 设置背景模糊半径（0 ~ 24）。
  Future<void> setBackgroundBlur(double blur) async {
    final normalized = blur.clamp(0.0, 24.0);
    if (_backgroundBlur == normalized) return;
    _backgroundBlur = normalized;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_bgBlurKey, normalized);
    notifyListeners();
  }

  /// 从相册选择图片并复制到应用永久目录。
  ///
  /// 返回是否成功设置。
  Future<String?> pickBackgroundImage() async {
    // 延迟导入避免非必要平台初始化
    final ImagePicker picker = ImagePicker();
    final xFile = await picker.pickImage(
      source: ImageSource.gallery,
      imageQuality: 88,
      maxWidth: 2560,
      maxHeight: 2560,
    );
    if (xFile == null) return null;

    final sourceFile = File(xFile.path);
    if (!await sourceFile.exists()) return null;

    // 复制到应用文档目录，避免临时文件被系统清理
    final docsDir = await getApplicationDocumentsDirectory();
    final ext = xFile.path.contains('.')
        ? xFile.path.substring(xFile.path.lastIndexOf('.'))
        : '.jpg';
    final permanentPath =
        '${docsDir.path}/bg_candidate_${DateTime.now().microsecondsSinceEpoch}$ext';
    await sourceFile.copy(permanentPath);
    return permanentPath;
  }

  /// 从相册选择图片并直接设为背景。
  Future<bool> pickAndSetBackgroundImage() async {
    final permanentPath = await pickBackgroundImage();
    if (permanentPath == null) return false;

    await applyBackgroundImage(permanentPath, BackgroundCrop.full);
    return !_backgroundError;
  }

  /// 丢弃一张尚未应用的候选背景图。
  Future<void> discardBackgroundImage(String path) async {
    try {
      final file = File(path);
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  /// 应用一张已经裁切的候选背景图，并清理旧文件。
  Future<void> applyBackgroundImage(String path, BackgroundCrop crop) async {
    final previousPath = _backgroundImagePath;
    await _updateBackground(path, crop, enabled: true);
    if (previousPath != null && previousPath != _backgroundImagePath) {
      await discardBackgroundImage(previousPath);
    }
  }

  Future<void> _updateBackground(
    String? path,
    BackgroundCrop crop, {
    required bool enabled,
    bool failed = false,
  }) async {
    _backgroundImagePath = path;
    _backgroundCrop = crop.normalized();
    _backgroundEnabled = enabled;
    await Future.wait([_saveBackground(), _refreshPalette(failed: failed)]);
  }

  Future<void> _saveBackground() async {
    final prefs = await SharedPreferences.getInstance();
    final path = _backgroundImagePath;
    await Future.wait([
      path == null
          ? prefs.remove(_bgImagePathKey)
          : prefs.setString(_bgImagePathKey, path),
      prefs.setStringList(
        _bgCropKey,
        _backgroundCrop.toJson().map((value) => value.toString()).toList(),
      ),
      prefs.setBool(_bgEnabledKey, _backgroundEnabled),
    ]);
  }

  Future<void> backgroundFailed(String path) async {
    if (_disposed || path != _backgroundImagePath) return;
    await _updateBackground(
      null,
      BackgroundCrop.full,
      enabled: false,
      failed: true,
    );
  }

  Future<void> clearBackgroundImage() async {
    final path = _backgroundImagePath;
    await setBackgroundImagePath(null);
    if (path != null && path != _backgroundImagePath) {
      await discardBackgroundImage(path);
    }
  }
}

/// 预设颜色项。
class _PresetColor {
  const _PresetColor({required this.name, required this.color});

  final String name;
  final Color color;
}
