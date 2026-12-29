import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:material_color_utilities/hct/hct.dart';

class AppTheme {
  static const blue = Color(0xFF1478FF);
  static const musicRed = Color(0xFFFF2D55);
  static const _transparentPageTransitions = PageTransitionsTheme(
    builders: <TargetPlatform, PageTransitionsBuilder>{
      TargetPlatform.android: PredictiveBackPageTransitionsBuilder(
        fallbackColor: Colors.transparent,
      ),
      TargetPlatform.fuchsia: ZoomPageTransitionsBuilder(
        allowSnapshotting: false,
        allowEnterRouteSnapshotting: false,
        backgroundColor: Colors.transparent,
      ),
      TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.linux: ZoomPageTransitionsBuilder(
        allowSnapshotting: false,
        allowEnterRouteSnapshotting: false,
        backgroundColor: Colors.transparent,
      ),
      TargetPlatform.macOS: CupertinoPageTransitionsBuilder(),
      TargetPlatform.windows: ZoomPageTransitionsBuilder(
        allowSnapshotting: false,
        allowEnterRouteSnapshotting: false,
        backgroundColor: Colors.transparent,
      ),
    },
  );

  static ThemeData light({
    Color? seedColor,
    bool transparentBackground = false,
    bool wallpaperColors = false,
  }) {
    return _theme(
      Brightness.light,
      seedColor: seedColor ?? blue,
      transparentBackground: transparentBackground,
      wallpaperColors: wallpaperColors,
    );
  }

  static ThemeData dark({
    Color? seedColor,
    bool transparentBackground = false,
    bool wallpaperColors = false,
  }) {
    return _theme(
      Brightness.dark,
      seedColor: seedColor ?? blue,
      transparentBackground: transparentBackground,
      wallpaperColors: wallpaperColors,
    );
  }

  // Preserve the wallpaper hue without letting a dark seed turn tabs navy.
  // Tone 49 leaves enough contrast for white labels on a solid button.
  static Color _accent(Color seed, bool dark) {
    final source = Hct.fromInt(seed.toARGB32());
    return Color(
      Hct.from(
        source.hue,
        source.chroma.clamp(54.0, 82.0),
        dark ? 76 : 49,
      ).toInt(),
    );
  }

  static ThemeData _theme(
    Brightness brightness, {
    Color seedColor = blue,
    bool transparentBackground = false,
    bool wallpaperColors = false,
  }) {
    final isDark = brightness == Brightness.dark;
    // Keep Material tone pairs together, including primary/onPrimary.
    final generated = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: brightness,
      dynamicSchemeVariant: wallpaperColors
          ? DynamicSchemeVariant.fidelity
          : DynamicSchemeVariant.tonalSpot,
    );
    // Glass surfaces and separators stay neutral in both modes.
    final scheme = generated.copyWith(
      primary: wallpaperColors
          ? _accent(seedColor, isDark)
          : isDark
          ? Color.lerp(seedColor, Colors.white, .18)!
          : seedColor,
      onPrimary: wallpaperColors
          ? (isDark ? Colors.black : Colors.white)
          : generated.onPrimary,
      secondary: wallpaperColors ? generated.secondary : musicRed,
      tertiary: wallpaperColors ? generated.tertiary : const Color(0xFF24C768),
      surface: isDark ? const Color(0xFF0B0C10) : Colors.white,
      surfaceContainerLowest: isDark ? const Color(0xFF06070A) : Colors.white,
      surfaceContainer: isDark
          ? const Color(0xFF151820)
          : const Color(0xFFF4F7FB),
      surfaceContainerHighest: isDark
          ? const Color(0xFF202430)
          : const Color(0xFFEFF5FF),
      onSurface: isDark ? Colors.white : const Color(0xFF080B12),
      onSurfaceVariant: isDark
          ? const Color(0xFFB0B8C6)
          : wallpaperColors
          ? const Color(0xFF687180)
          : const Color(0xFF6F7785),
      outline: isDark ? const Color(0xFF4D5668) : const Color(0xFFD2DAE7),
      outlineVariant: isDark
          ? const Color(0xFF303747)
          : const Color(0xFFE7EDF7),
    );
    return ThemeData(
      useMaterial3: true,
      colorScheme: scheme,
      pageTransitionsTheme: transparentBackground
          ? _transparentPageTransitions
          : const PageTransitionsTheme(),
      scaffoldBackgroundColor: transparentBackground
          ? Colors.transparent
          : (isDark ? const Color(0xFF06070A) : Colors.white),
      textTheme: const TextTheme(
        labelSmall: TextStyle(fontSize: 10, height: 1.2),
        bodySmall: TextStyle(fontSize: 12, height: 1.3),
        labelMedium: TextStyle(fontSize: 12, height: 1.3),
        bodyMedium: TextStyle(fontSize: 14, height: 1.4),
        labelLarge: TextStyle(fontSize: 14, height: 1.4),
        bodyLarge: TextStyle(fontSize: 16, height: 1.4),
        titleSmall: TextStyle(
          fontSize: 16,
          height: 1.4,
          fontWeight: FontWeight.w600,
        ),
        titleMedium: TextStyle(
          fontSize: 18,
          height: 1.4,
          fontWeight: FontWeight.w600,
        ),
        titleLarge: TextStyle(
          fontSize: 20,
          height: 1.4,
          fontWeight: FontWeight.w700,
        ),
        headlineSmall: TextStyle(
          fontSize: 20,
          height: 1.4,
          fontWeight: FontWeight.w700,
        ),
        headlineMedium: TextStyle(
          fontSize: 22,
          height: 1.4,
          fontWeight: FontWeight.w700,
        ),
        displaySmall: TextStyle(
          fontSize: 22,
          height: 1.4,
          fontWeight: FontWeight.w700,
        ),
      ),
      fontFamilyFallback: const [
        'SF Pro Display',
        'SF Pro Text',
        'Roboto',
        'Arial',
      ],
      appBarTheme: AppBarTheme(
        centerTitle: false,
        elevation: 0,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: scheme.onSurface,
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          highlightColor: scheme.primary.withValues(alpha: .08),
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        margin: EdgeInsets.zero,
        color: scheme.surface,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 44),
          textStyle: const TextStyle(fontWeight: FontWeight.w800),
          shape: const StadiumBorder(),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: isDark ? const Color(0xFF171A22) : Colors.white,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(
            color: scheme.outlineVariant.withValues(alpha: .72),
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: scheme.primary, width: 1.3),
        ),
      ),
    );
  }
}
