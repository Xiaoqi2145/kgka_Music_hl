import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../models/loudness_data.dart';
import '../models/music_models.dart';
import '../services/download_options.dart';
import '../services/download_service.dart';
import '../services/music_api.dart';
import '../services/shared_playback_source.dart';

/// 下载状态枚举。
enum DownloadStatus { notDownloaded, downloading, downloaded, failed }

/// 下载条目。
class DownloadEntry {
  const DownloadEntry({
    required this.song,
    required this.quality,
    required this.status,
    this.progress = 0,
    this.filePath,
    this.error,
    this.downloadedAt,
    this.loudness,
  });

  final Song song;
  final AudioQuality quality;
  final DownloadStatus status;
  final double progress;
  final String? filePath;
  final String? error;
  final DateTime? downloadedAt;
  final LoudnessData? loudness;

  DownloadEntry copyWith({
    DownloadStatus? status,
    double? progress,
    String? filePath,
    bool clearFilePath = false,
    String? error,
    DateTime? downloadedAt,
    LoudnessData? loudness,
  }) {
    return DownloadEntry(
      song: song,
      quality: quality,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      filePath: clearFilePath ? null : (filePath ?? this.filePath),
      error: error,
      downloadedAt: downloadedAt ?? this.downloadedAt,
      loudness: loudness ?? this.loudness,
    );
  }
}

/// 播放缓存条目。
class PlayCacheEntry {
  const PlayCacheEntry({
    required this.cacheKey,
    required this.song,
    required this.quality,
    required this.filePath,
    required this.size,
    required this.cachedAt,
    required this.lastAccessedAt,
    this.loudness,
  });

  final String cacheKey;
  final Song song;
  final AudioQuality quality;
  final String filePath;
  final int size;
  final DateTime cachedAt;
  final DateTime lastAccessedAt;
  final LoudnessData? loudness;
}

/// 下载与播放缓存控制器。
///
/// 管理用户主动下载（持久目录）和播放缓存（临时目录）。
/// 下载状态通过 [DownloadStatus] + [entryFor] 查询，UI 用 AnimatedBuilder 监听。
class DownloadController extends ChangeNotifier {
  DownloadController(this._service, this._api);

  final DownloadService _service;
  final MusicApi _api;

  static const _downloadsIndexKey = 'ka_music_downloads_index';
  static const _playCacheIndexKey = 'ka_music_play_cache_index';
  static const _playCacheMaxBytesKey = 'settings.play_cache_max_bytes';

  final Map<String, DownloadEntry> _downloads = {}; // key = hash
  final Map<String, PlayCacheEntry> _playCache = {}; // key = hash_quality
  final Map<String, Object> _downloadAttempts = {};
  final Map<Object, String> _copyingPlayCachePaths = {};
  final Map<String, Future<void>> _playCacheTasks = {};
  final Map<String, Object> _playCacheRequests = {};
  final _captures = <String, SharedPlaybackSource>{};
  int _playCacheEpoch = 0;
  bool _clearingPlayCache = false;
  String? _activePlayCachePath;

  /// 已武装、等待原生过界的下一曲缓存文件；与 [_activePlayCachePath]
  /// 同时受保护，二者互不覆盖。
  String? _armedNextCachePath;
  bool _initialized = false;
  bool _disposed = false;
  Future<void>? _initializing;
  Timer? _playCachePersistTimer;
  Future<void>? _playCachePersistFuture;
  int playCacheMaxBytes = AppConfig.defaultPlayCacheMaxBytes;

  /// 下载选项：命名方式、下载音质与是否写入标签。
  DownloadOptions downloadOptions = const DownloadOptions();

  /// 启动时加载索引并校验文件存在性。并发调用共享同一个初始化 Future。
  Future<void> initialize() {
    if (_initialized) return Future<void>.value();
    return _initializing ??= _initialize();
  }

  Future<void> _initialize() async {
    try {
      await _loadPlayCacheSettings();
      await _loadDownloadOptions();
      await _loadDownloads();
      await _loadPlayCache();
      await _service.cleanPlayCacheOrphans(
        _playCache.values.map((entry) => entry.filePath).toSet(),
      );
      await _prunePlayCache(excludePaths: const {});
      _initialized = true;
    } finally {
      _initializing = null;
      notifyListeners();
    }
  }

  Future<void> _loadDownloadOptions() async {
    downloadOptions = await DownloadOptions.load();
    _service.applyOptions(downloadOptions);
  }

  /// 更新下载选项并立即生效。
  Future<void> setDownloadOptions(DownloadOptions options) async {
    downloadOptions = options;
    _service.applyOptions(options);
    notifyListeners();
    await options.persist();
  }

  Future<void> _loadPlayCacheSettings() async {
    final prefs = await SharedPreferences.getInstance();
    playCacheMaxBytes = _normalizePlayCacheMaxBytes(
      prefs.getInt(_playCacheMaxBytesKey) ?? playCacheMaxBytes,
    );
  }

  int _normalizePlayCacheMaxBytes(int value) {
    return value.clamp(
      AppConfig.minPlayCacheMaxBytes,
      AppConfig.maxPlayCacheMaxBytes,
    );
  }

  Future<void> _loadDownloads() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_downloadsIndexKey);
    if (raw == null || raw.isEmpty) return;
    var relocated = false;
    try {
      final list = jsonDecode(raw);
      if (list is! List) return;
      for (final item in list.whereType<Map<String, dynamic>>()) {
        try {
          final songJson = item['song'];
          if (songJson is! Map) continue;
          final song = Song.fromCache(songJson.cast<String, dynamic>());
          final quality = AudioQuality.fromApiValue(item['quality'] as String?);
          final storedPath = item['filePath'] as String?;
          if (song.hash.isEmpty || storedPath == null) continue;
          final published = await _service.isPublished(storedPath);
          final filePath = published
              ? storedPath
              : await _service.relocateDownload(
                  song: song,
                  quality: quality,
                  sourcePath: storedPath,
                );
          if (filePath != storedPath) relocated = true;
          if (await _service.fileSize(filePath) <= 0) continue;
          final downloadedAtStr = item['downloadedAt'] as String?;
          final loudnessJson = item['loudness'];
          _downloads[song.hash] = DownloadEntry(
            song: song,
            quality: quality,
            status: DownloadStatus.downloaded,
            filePath: filePath,
            downloadedAt: downloadedAtStr != null
                ? DateTime.tryParse(downloadedAtStr)
                : null,
            loudness: loudnessJson is Map
                ? LoudnessData.fromJson(loudnessJson.cast<String, dynamic>())
                : null,
          );
        } catch (_) {
          // Skip a malformed row without losing the remaining download index.
        }
      }
    } finally {
      if (relocated) await _persistDownloads();
      await _service.removeLegacyDownloadDirIfEmpty();
    }
  }

  Future<void> _loadPlayCache() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_playCacheIndexKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = jsonDecode(raw);
      if (list is! List) return;
      for (final item in list.whereType<Map<String, dynamic>>()) {
        try {
          final cacheKey = item['cacheKey'] as String? ?? '';
          final filePath = item['filePath'] as String?;
          final songJson = item['song'];
          if (cacheKey.isEmpty || filePath == null || songJson is! Map) {
            continue;
          }
          final size = await _service.fileSize(filePath);
          if (size == 0) continue;
          final song = Song.fromCache(songJson.cast<String, dynamic>());
          if (song.hash.isEmpty ||
              _service.cacheKeyFor(
                    song,
                    AudioQuality.fromApiValue(item['quality'] as String?),
                  ) !=
                  cacheKey) {
            continue;
          }
          final quality = AudioQuality.fromApiValue(item['quality'] as String?);
          final cachedAtStr = item['cachedAt'] as String?;
          final loudnessJson = item['loudness'];
          _playCache[cacheKey] = PlayCacheEntry(
            cacheKey: cacheKey,
            song: song,
            quality: quality,
            filePath: filePath,
            size: size,
            cachedAt: cachedAtStr != null
                ? DateTime.tryParse(cachedAtStr) ?? DateTime.now()
                : DateTime.now(),
            lastAccessedAt:
                DateTime.tryParse(item['lastAccessedAt'] as String? ?? '') ??
                (cachedAtStr != null
                    ? DateTime.tryParse(cachedAtStr) ?? DateTime.now()
                    : DateTime.now()),
            loudness: loudnessJson is Map
                ? LoudnessData.fromJson(loudnessJson.cast<String, dynamic>())
                : null,
          );
        } catch (_) {
          // Skip a malformed row without losing the remaining play-cache index.
        }
      }
    } catch (_) {}
  }

  Future<void> _persistDownloads() async {
    final prefs = await SharedPreferences.getInstance();
    final list = _downloads.values
        .where((e) => e.status == DownloadStatus.downloaded)
        .map(
          (e) => {
            'song': e.song.toCache(),
            'quality': e.quality.apiValue,
            'filePath': e.filePath,
            'downloadedAt': e.downloadedAt?.toIso8601String(),
            if (e.loudness != null) 'loudness': e.loudness!.toJson(),
          },
        )
        .toList();
    await prefs.setString(_downloadsIndexKey, jsonEncode(list));
  }

  Future<void> _persistPlayCache() async {
    final prefs = await SharedPreferences.getInstance();
    final list = _playCache.values
        .map(
          (e) => {
            'cacheKey': e.cacheKey,
            'song': e.song.toCache(),
            'quality': e.quality.apiValue,
            'filePath': e.filePath,
            'size': e.size,
            'cachedAt': e.cachedAt.toIso8601String(),
            'lastAccessedAt': e.lastAccessedAt.toIso8601String(),
            if (e.loudness != null) 'loudness': e.loudness!.toJson(),
          },
        )
        .toList();
    await prefs.setString(_playCacheIndexKey, jsonEncode(list));
  }

  void _schedulePlayCachePersist() {
    _playCachePersistTimer?.cancel();
    _playCachePersistTimer = Timer(
      const Duration(seconds: 5),
      () => unawaited(flush()),
    );
  }

  Future<void> flush() async {
    await initialize();
    _playCachePersistTimer?.cancel();
    _playCachePersistTimer = null;
    final pending = _playCachePersistFuture;
    // A previous snapshot may predate this publication. Serialize each write.
    final future = pending == null
        ? _persistPlayCache()
        : pending.catchError((Object _) {}).then((_) => _persistPlayCache());
    _playCachePersistFuture = future;
    try {
      await future;
    } finally {
      if (identical(_playCachePersistFuture, future)) {
        _playCachePersistFuture = null;
      }
    }
  }

  // ===== 查询 =====

  /// 返回本地文件路径：优先已下载 > 播放缓存（按当前音质）。无则 null。
  String? localPathFor(Song song, AudioQuality quality) {
    return localSourceFor(song, quality)?.path;
  }

  /// Mark the source currently committed by the player so LRU never deletes it.
  void setActivePlaybackPath(String? path) {
    _activePlayCachePath = _protectedPath(path);
  }

  /// Mark the **armed next** source so LRU never deletes it while it waits for
  /// the native boundary (up to 30s). Must not evict the currently playing
  /// source's protection, so it is tracked separately.
  void setArmedNextPath(String? path) {
    _armedNextCachePath = _protectedPath(path);
  }

  /// 当前播放、已武装下一曲和正在转存的缓存不可清理。
  bool isPlayCacheProtected(PlayCacheEntry entry) =>
      entry.filePath == _activePlayCachePath ||
      entry.filePath == _armedNextCachePath ||
      _copyingPlayCachePaths.containsValue(entry.filePath);

  String? _protectedPath(String? path) =>
      path != null && _playCache.values.any((entry) => entry.filePath == path)
      ? path
      : null;

  /// 返回本地音频及其持久化响度元数据，优先级与 [localPathFor] 一致。
  ({String path, LoudnessData? loudness})? localSourceFor(
    Song song,
    AudioQuality quality,
  ) {
    final key = _service.cacheKeyFor(song, quality);
    // 优先已下载（同音质）
    final download = _downloads[song.hash];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null &&
        _service.cacheKeyFor(download!.song, download.quality) == key) {
      return (path: download.filePath!, loudness: download.loudness);
    }
    // 其次播放缓存
    return cachedSourceFor(song, quality);
  }

  ({String path, LoudnessData? loudness})? cachedSourceFor(
    Song song,
    AudioQuality quality,
  ) {
    final key = _service.cacheKeyFor(song, quality);
    final cache = _playCache[key];
    if (cache != null) {
      final now = DateTime.now();
      _playCache[key] = PlayCacheEntry(
        cacheKey: cache.cacheKey,
        song: cache.song,
        quality: cache.quality,
        filePath: cache.filePath,
        size: cache.size,
        cachedAt: cache.cachedAt,
        lastAccessedAt: now,
        loudness: cache.loudness,
      );
      _schedulePlayCachePersist();
      return (path: cache.filePath, loudness: cache.loudness);
    }
    return null;
  }

  bool isDownloaded(Song song) =>
      _downloads[song.hash]?.status == DownloadStatus.downloaded;

  DownloadEntry? entryFor(Song song) => _downloads[song.hash];

  List<Song> get downloadedSongs => _downloads.values
      .where((e) => e.status == DownloadStatus.downloaded)
      .map((e) => e.song)
      .toList();

  List<DownloadEntry> get downloadEntries => _downloads.values.toList();

  List<PlayCacheEntry> get playCacheEntries => _playCache.values.toList();

  /// 获取下载目录大小（字节）。
  Future<int> getDownloadDirSize() => _service.getDownloadDirSize();

  /// 获取播放缓存目录大小（字节）。
  Future<int> getPlayCacheDirSize() => _service.getPlayCacheDirSize();

  /// 设置播放缓存上限（字节），并立即按新上限清理。
  Future<void> setPlayCacheMaxBytes(int bytes) async {
    final normalized = _normalizePlayCacheMaxBytes(bytes);
    if (playCacheMaxBytes == normalized) return;
    playCacheMaxBytes = normalized;
    notifyListeners();

    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_playCacheMaxBytesKey, normalized);
    await _prunePlayCache();
  }

  // ===== 下载操作 =====

  /// 按下载选项发起下载；音质未指定时沿用给定播放音质。
  Future<void> downloadWithOptions(Song song, AudioQuality playbackQuality) {
    return download(song, downloadOptions.resolveQuality(playbackQuality));
  }

  /// 用户主动下载歌曲；同音质播放缓存直接复制，不请求远程地址。
  Future<void> download(Song song, AudioQuality quality) async {
    final hash = song.hash;
    final existing = _downloads[hash];
    if (existing?.status == DownloadStatus.downloading) return;
    if (existing?.status == DownloadStatus.downloaded) return;

    final attempt = Object();
    _downloadAttempts[hash] = attempt;
    bool isCurrent() => identical(_downloadAttempts[hash], attempt);
    _downloads[hash] = DownloadEntry(
      song: song,
      quality: quality,
      status: DownloadStatus.downloading,
    );
    notifyListeners();

    String? copyingPath;
    try {
      final key = _service.cacheKeyFor(song, quality);
      final cache = _playCache[key];
      String path;
      LoudnessData? loudness;
      if (cache != null) {
        copyingPath = cache.filePath;
        _copyingPlayCachePaths[attempt] = copyingPath;
      }
      final cacheExists =
          cache != null && await _service.fileSize(cache.filePath) > 0;
      if (!isCurrent()) return;
      if (cacheExists) {
        path = await _service.copyPlaybackCacheToDownload(
          song: song,
          quality: quality,
          sourcePath: cache.filePath,
        );
        loudness = cache.loudness;
      } else {
        final playUrl = song.isCloudDrive
            ? await _api.cloudSongUrl(song)
            : await _api.songUrl(song, quality: quality);
        if (!isCurrent()) return;
        if (playUrl.url.isEmpty) {
          throw Exception('这首歌暂时没有可播放地址');
        }
        loudness = playUrl.loudness;
        path = await _service.download(
          song: song,
          quality: quality,
          url: playUrl.url,
          onProgress: (received, total) {
            if (!isCurrent()) return;
            final entry = _downloads[hash];
            if (entry?.status == DownloadStatus.downloading) {
              _downloads[hash] = entry!.copyWith(
                progress: total > 0 ? received / total : 0.0,
              );
              notifyListeners();
            }
          },
        );
      }
      if (!isCurrent()) return;
      _downloads[hash] = DownloadEntry(
        song: song,
        quality: quality,
        status: DownloadStatus.downloaded,
        progress: 1,
        filePath: path,
        downloadedAt: DateTime.now(),
        loudness: loudness,
      );
      notifyListeners();
      await _persistDownloads();
    } catch (error) {
      if (!isCurrent()) return;
      _downloads[hash] = DownloadEntry(
        song: song,
        quality: quality,
        status: DownloadStatus.failed,
        error: error.toString(),
      );
      notifyListeners();
    } finally {
      if (isCurrent()) _downloadAttempts.remove(hash);
      _copyingPlayCachePaths.remove(attempt);
    }
  }

  /// 先撤销尝试身份，再取消 IO，迟到的进度、结果和错误均不得回填。
  Future<void> cancelDownload(Song song) async {
    final hash = song.hash;
    final entry = _downloads[hash];
    if (entry?.status != DownloadStatus.downloading) return;
    final key = _service.cacheKeyFor(song, entry!.quality);
    _downloadAttempts.remove(hash);
    _downloads.remove(hash);
    notifyListeners();
    await _service.cancel(key);
  }

  /// 删除单个已下载歌曲。
  Future<void> deleteDownload(Song song) async {
    final hash = song.hash;
    final entry = _downloads[hash];
    if (entry == null || entry.status == DownloadStatus.downloading) return;
    if (entry.status == DownloadStatus.downloaded && entry.filePath != null) {
      await _service.deleteFile(entry.filePath!);
    }
    _downloads.remove(hash);
    notifyListeners();
    await _persistDownloads();
  }

  /// 清空所有已下载歌曲。
  Future<void> clearAllDownloads() async {
    final completed = _downloads.values
        .where((entry) => entry.status == DownloadStatus.downloaded)
        .toList();
    for (final entry in completed) {
      if (entry.filePath != null) {
        await _service.deleteFile(entry.filePath!);
      }
      if (identical(_downloads[entry.song.hash], entry)) {
        _downloads.remove(entry.song.hash);
      }
    }
    notifyListeners();
    await _persistDownloads();
  }

  // ===== 播放缓存 =====

  /// 后台缓存当前播放歌曲（首播后调用）。url 来自 songUrl 结果。
  Future<void> cacheForPlayback(
    Song song,
    AudioQuality quality,
    String url, {
    LoudnessData? loudness,
    SharedPlaybackSource? capture,
  }) {
    if (_clearingPlayCache) return Future<void>.value();
    final key = _service.cacheKeyFor(song, quality);
    final pending = _playCacheTasks[key];
    if (pending != null) return pending;
    final request = Object();
    _playCacheRequests[key] = request;
    if (capture != null) _captures[key] = capture;
    final future =
        _cacheForPlayback(
          song,
          quality,
          url,
          loudness,
          request,
          _playCacheEpoch,
        ).whenComplete(() {
          _captures.remove(key);
          _playCacheTasks.remove(key);
          if (identical(_playCacheRequests[key], request)) {
            _playCacheRequests.remove(key);
          }
        });
    _playCacheTasks[key] = future;
    return future;
  }

  Future<void> _cacheForPlayback(
    Song song,
    AudioQuality quality,
    String url,
    LoudnessData? loudness,
    Object request,
    int epoch,
  ) async {
    final key = _service.cacheKeyFor(song, quality);
    // 已有缓存或已在下载则跳过
    final existing = _playCache[key];
    if (existing != null) {
      final now = DateTime.now();
      _playCache[key] = PlayCacheEntry(
        cacheKey: existing.cacheKey,
        song: existing.song,
        quality: existing.quality,
        filePath: existing.filePath,
        size: existing.size,
        cachedAt: existing.cachedAt,
        lastAccessedAt: now,
        loudness:
            existing.loudness ??
            (loudness?.canNormalize == true ? loudness : null),
      );
      _schedulePlayCachePersist();
      return;
    }
    final download = _downloads[song.hash];
    if (download?.status == DownloadStatus.downloading) return;
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null &&
        _service.cacheKeyFor(download!.song, download.quality) == key) {
      return;
    }

    try {
      final capture = _captures[key];
      String? path;
      if (capture != null) {
        final file = await capture.takeFile();
        if (!identical(_playCacheRequests[key], request) ||
            epoch != _playCacheEpoch) {
          if (file != null) await _service.deleteFile(file.path);
          return;
        }
        if (file != null) {
          try {
            path = await _service.publishPlaybackStream(file, song, quality);
          } catch (_) {
            await _service.deleteFile(file.path);
            rethrow;
          }
        }
      }
      path ??= await _service.cacheForPlayback(
        song: song,
        quality: quality,
        url: url,
      );
      final size = await _service.fileSize(path);
      if (epoch != _playCacheEpoch ||
          !identical(_playCacheRequests[key], request)) {
        await _service.deleteFile(path);
        return;
      }
      _playCache[key] = PlayCacheEntry(
        cacheKey: key,
        song: song,
        quality: quality,
        filePath: path,
        size: size,
        cachedAt: DateTime.now(),
        lastAccessedAt: DateTime.now(),
        loudness: loudness,
      );
      notifyListeners();
      await flush();
      // LRU 清理
      await _prunePlayCache(excludePaths: {path});
    } catch (_) {
      // 播放缓存失败静默忽略
    }
  }

  /// 为旧版索引中的本地音频补写响度元数据。
  Future<void> updateLocalLoudness(
    Song song,
    AudioQuality quality,
    LoudnessData loudness,
  ) async {
    if (!loudness.canNormalize) return;
    final key = _service.cacheKeyFor(song, quality);
    final download = _downloads[song.hash];
    if (download?.status == DownloadStatus.downloaded &&
        download?.filePath != null &&
        _service.cacheKeyFor(download!.song, download.quality) == key) {
      _downloads[song.hash] = download.copyWith(loudness: loudness);
      await _persistDownloads();
      return;
    }

    final cache = _playCache[key];
    if (cache == null) return;
    _playCache[key] = PlayCacheEntry(
      cacheKey: cache.cacheKey,
      song: cache.song,
      quality: cache.quality,
      filePath: cache.filePath,
      size: cache.size,
      cachedAt: cache.cachedAt,
      lastAccessedAt: cache.lastAccessedAt,
      loudness: loudness,
    );
    _schedulePlayCachePersist();
  }

  Future<void> cancelPlaybackCache(Song song, AudioQuality quality) async {
    final key = _service.cacheKeyFor(song, quality);
    _playCacheRequests.remove(key);
    _captures[key]?.abandon();
    await _service.cancelPlayCache(key);
  }

  /// 清理可删除的播放缓存，保留当前播放、下一曲及转存中的文件。
  Future<void> clearPlayCache() async {
    if (_clearingPlayCache) return;
    _clearingPlayCache = true;
    _playCacheEpoch++;
    try {
      final pending = Map.of(_playCacheTasks);
      for (final key in pending.keys) {
        _captures[key]?.abandon();
        await _service.cancelPlayCache(key);
      }
      await Future.wait(pending.values);
      for (final entry in _playCache.values.toList()) {
        if (isPlayCacheProtected(entry)) continue;
        await _service.deleteFile(entry.filePath);
        if (identical(_playCache[entry.cacheKey], entry)) {
          _playCache.remove(entry.cacheKey);
        }
      }
      notifyListeners();
      await flush();
    } finally {
      _clearingPlayCache = false;
    }
  }

  Future<bool> invalidateLocalSource(
    Song song,
    AudioQuality quality, {
    required String path,
  }) async {
    final key = _service.cacheKeyFor(song, quality);
    final cache = _playCache[key];
    if (cache != null && cache.filePath == path) {
      _playCache.remove(key);
      notifyListeners();
      await flush();
      await _service.deleteFile(path);
      return true;
    }
    final download = _downloads[song.hash];
    if (download != null &&
        download.status == DownloadStatus.downloaded &&
        download.filePath == path &&
        _service.cacheKeyFor(download.song, download.quality) == key) {
      _downloads[song.hash] = download.copyWith(
        status: DownloadStatus.failed,
        clearFilePath: true,
        error: '本地文件损坏，请重新下载',
      );
      notifyListeners();
      await _persistDownloads();
      await _service.deleteFile(path);
      return true;
    }
    return false;
  }

  Future<void> deletePlayCache(Song song, AudioQuality quality) async {
    final key = _service.cacheKeyFor(song, quality);
    final entry = _playCache[key];
    if (entry != null && !isPlayCacheProtected(entry)) {
      await _service.deleteFile(entry.filePath);
      _playCache.remove(key);
      notifyListeners();
      _schedulePlayCachePersist();
    }
  }

  Future<void> _prunePlayCache({Set<String> excludePaths = const {}}) async {
    final entries =
        _playCache.values
            .map(
              (e) => (
                cacheKey: e.cacheKey,
                filePath: e.filePath,
                size: e.size,
                cachedAt: e.lastAccessedAt,
              ),
            )
            .toList()
          ..sort((a, b) => a.cachedAt.compareTo(b.cachedAt));

    final protected = <String>{
      ...excludePaths,
      ?_activePlayCachePath,
      ?_armedNextCachePath,
      ..._copyingPlayCachePaths.values,
    };
    final removed = await _service.prunePlayCache(
      entries,
      excludePaths: protected,
      maxBytes: playCacheMaxBytes,
    );

    if (removed.isNotEmpty) {
      for (final key in removed) {
        _playCache.remove(key);
      }
      notifyListeners();
      _schedulePlayCachePersist();
    }
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    if (_initialized) unawaited(flush());
    _playCachePersistTimer?.cancel();
    _disposed = true;
    super.dispose();
  }
}
