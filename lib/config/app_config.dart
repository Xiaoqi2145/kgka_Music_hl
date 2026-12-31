import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppConfig {
  const AppConfig._();

  static const appName = 'KA Music';
  static const appVersion = '2.2.0';
  static const appVersionCode = '220';

  static const _defaultApiBaseUrl = 'https://music.api.hoilai.cn';
  static const _legacyDefaultApiBaseUrls = {'https://music.api.hoilai.com'};
  static const _customBaseUrlKey = 'settings.custom_api_base_url';

  static const apiBaseUrl = String.fromEnvironment(
    'KA_MUSIC_API_BASE_URL',
    defaultValue: _defaultApiBaseUrl,
  );

  static const debugLyrics = bool.fromEnvironment(
    'KA_MUSIC_DEBUG_LYRICS',
    defaultValue: true,
  );

  // ===== 缓存与下载配置 =====
  /// 数据缓存目录名 / 下载目录名 / 播放缓存目录名
  static const cacheDirName = 'ka_music_cache';

  /// 下载文件存放于系统下载目录下的该子目录。
  static const downloadDirName = 'KA Music';

  /// 旧版本放置下载文件的目录，仅用于迁移。
  static const legacyDownloadDirName = 'ka_music_downloads';
  static const playCacheDirName = 'ka_music_play_cache';

  /// JSON 数据缓存容量上限（超额后按访问时间淘汰）。
  static const maxDataCacheBytes = 256 * 1024 * 1024; // 256MB

  /// 数据缓存 TTL（分级）
  static const homeCacheTtl = Duration(minutes: 30);
  static const userProfileTtl = Duration(hours: 6);
  static const userPlaylistsTtl = Duration(minutes: 15);
  static const likedSongsTtl = Duration(minutes: 5);
  static const playlistDetailTtl = Duration(hours: 24); // 歌单/专辑详情
  static const createdPlaylistTtl = Duration(minutes: 15);
  static const collectedPlaylistTtl = Duration(hours: 1);
  static const publicPlaylistTtl = Duration(hours: 2);
  static const albumTtl = Duration(days: 7);
  static const cacheRetryDelay = Duration(minutes: 1);

  // The daily endpoint exposes a creation date but no reset timestamp.
  static DateTime recommendationDayStart(DateTime now) {
    const offset = Duration(hours: 8);
    final local = now.toUtc().add(offset);
    return DateTime.utc(local.year, local.month, local.day).subtract(offset);
  }

  /// 播放缓存大小上限（超过则按 LRU 清理），下载不设上限（用户主动管理）
  static const defaultPlayCacheMaxBytes = 300 * 1024 * 1024; // 300MB
  static const minPlayCacheMaxBytes = 100 * 1024 * 1024; // 100MB
  static const maxPlayCacheMaxBytes = 10 * 1024 * 1024 * 1024; // 10GB

  /// 缩略图缓存大小上限（超过则按 LRU 清理）
  static const defaultArtworkCacheMaxBytes = 512 * 1024 * 1024; // 512MB
  static const minArtworkCacheMaxBytes = 64 * 1024 * 1024; // 64MB
  static const maxArtworkCacheMaxBytes = 4 * 1024 * 1024 * 1024; // 4GB

  /// 下载并发数
  static const maxConcurrentDownloads = 3;

  /// User-configured API base URL override. When non-null, takes precedence
  /// over the compile-time `apiBaseUrl`.
  static String? _customBaseUrl;
  static final apiSourceRevision = ValueNotifier(0);

  /// The effective API base URL (custom if set, otherwise the default).
  static String get effectiveBaseUrl => _customBaseUrl ?? apiBaseUrl;

  static bool get usesHostedApi =>
      effectiveBaseUrl == _defaultApiBaseUrl ||
      effectiveBaseUrl == '$_defaultApiBaseUrl/';

  /// Whether the user has set a custom API base URL.
  static bool get hasCustomBaseUrl => _customBaseUrl != null;

  /// The custom API base URL, or null if using the default.
  static String? get customBaseUrl => _customBaseUrl;

  /// The default (built-in) API base URL.
  static String get defaultApiBaseUrl => apiBaseUrl;

  /// Load the custom API base URL from persistent storage.
  static Future<void> loadCustomBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_customBaseUrlKey);
    final normalized = stored?.trim();
    if (normalized != null &&
        normalized.isNotEmpty &&
        !_legacyDefaultApiBaseUrls.contains(normalized)) {
      _customBaseUrl = normalized;
    } else {
      _customBaseUrl = null;
      if (stored != null) {
        await prefs.remove(_customBaseUrlKey);
      }
    }
  }

  /// Save a custom API base URL. Pass `null` or empty to reset to default.
  static Future<void> saveCustomBaseUrl(String? url) async {
    final prefs = await SharedPreferences.getInstance();
    final trimmed = url?.trim();
    final previous = effectiveBaseUrl;
    if (trimmed == null ||
        trimmed.isEmpty ||
        trimmed == apiBaseUrl ||
        _legacyDefaultApiBaseUrls.contains(trimmed)) {
      _customBaseUrl = null;
      if (effectiveBaseUrl != previous) apiSourceRevision.value++;
      await prefs.remove(_customBaseUrlKey);
    } else {
      _customBaseUrl = trimmed;
      if (effectiveBaseUrl != previous) apiSourceRevision.value++;
      await prefs.setString(_customBaseUrlKey, trimmed);
    }
  }

  static Uri apiUri(String path, [Map<String, Object?> query = const {}]) {
    final base = Uri.parse(effectiveBaseUrl);
    final cleanPath = path.startsWith('/') ? path.substring(1) : path;
    final normalizedBasePath = base.path.endsWith('/')
        ? base.path
        : '${base.path}/';

    return base.replace(
      path: '$normalizedBasePath$cleanPath',
      queryParameters: {
        for (final entry in query.entries)
          if (entry.value != null && entry.value.toString().isNotEmpty)
            entry.key: entry.value.toString(),
      },
    );
  }
}
