import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import 'network_status.dart';

/// 缓存读取结果。
class CacheResult<T> {
  const CacheResult({required this.data, required this.isStale, this.savedAt});

  final DateTime? savedAt;

  final T data;

  /// 是否已超过 TTL（过期）。
  final bool isStale;
}

/// 统一数据缓存服务。
///
/// 每条磁盘缓存保存一个带时间戳的 JSON 对象。
/// `{ "savedAt": <毫秒时间戳>, "payload": <任意 JSON> }`
///
/// 核心方法 [swr] 封装 stale-while-revalidate 模式：先返回缓存立即显示，
/// 后台静默刷新，失败时降级到缓存。该模式推广自 AuthController 已有的
/// 「先缓存后刷新 + 失败降级」逻辑。
class CacheService extends ChangeNotifier {
  CacheService({
    Directory? directory,
    this.networkStatus,
    DateTime Function()? now,
    int maxCacheBytes = AppConfig.maxDataCacheBytes,
  }) : _now = now ?? DateTime.now,
       _directoryOverride = directory,
       _maxCacheBytes = maxCacheBytes;

  static const _savedAtKey = 'savedAt';
  static const _payloadKey = 'payload';
  static const _cacheDirectoryName = AppConfig.cacheDirName;
  static const _legacyCacheDirectoryName = 'data_cache';

  final DateTime Function() _now;
  final Future<NetworkStatus> Function()? networkStatus;
  final _refreshes = <String, Future<dynamic>>{};
  final _retryAfter = <String, DateTime>{};

  Future<bool> get offline async =>
      await networkStatus?.call() == NetworkStatus.offline;

  /// Only the owner of a refresh may publish its result. Removing a key
  /// detaches pending work, so a late response cannot undo an edit.
  Future<T> revalidate<T>(
    String key,
    Future<T> Function() fetch, {
    bool force = false,
    Future<void> Function(T value)? publish,
  }) async {
    final pending = _refreshes[key];
    if (pending != null) return await pending as T;
    final now = _now();
    _retryAfter.removeWhere((_, until) => !now.isBefore(until));
    if (!force && _retryAfter.containsKey(key)) {
      throw StateError('刷新失败，请稍后重试');
    }
    late final Future<T> job;
    bool current() => identical(_refreshes[key], job);
    job = Future<T>.microtask(() async {
      if (await offline) throw const SocketException('当前无网络');
      if (!current()) throw StateError('缓存已失效');
      try {
        final value = await fetch();
        if (!current()) throw StateError('缓存已失效');
        _retryAfter.remove(key);
        try {
          await publish?.call(value);
        } catch (error) {
          // A failed disk write must not hide a successful network response.
          debugPrint('[KA Music][cache] write failed: $error');
        }
        if (!current()) throw StateError('缓存已失效');
        return value;
      } catch (_) {
        if (current()) _retryAfter[key] = _now().add(AppConfig.cacheRetryDelay);
        rethrow;
      }
    });
    _refreshes[key] = job;
    try {
      return await job;
    } finally {
      if (current()) _refreshes.remove(key);
    }
  }

  final Directory? _directoryOverride;
  final int _maxCacheBytes;
  static final Map<String, Future<void>> _writes = <String, Future<void>>{};
  static int _temporaryFileSerial = 0;
  int _writesSincePrune = 0;
  Future<void>? _pruning;
  int _clearGeneration = 0;

  int get clearGeneration => _clearGeneration;

  Future<Directory> _cacheDirectory() async {
    final override = _directoryOverride;
    final directory =
        override ??
        Directory(
          '${(await getApplicationSupportDirectory()).path}/$_cacheDirectoryName',
        );
    if (!directory.existsSync()) await directory.create(recursive: true);
    return directory;
  }

  Future<Directory> _legacyCacheDirectory() async {
    final base = await getTemporaryDirectory();
    return Directory('${base.path}/$_legacyCacheDirectoryName');
  }

  Future<File> _cacheFile(String key) async {
    final directory = await _cacheDirectory();
    final name = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    return File('${directory.path}/$name.json');
  }

  Future<File> _legacyCacheFile(String key) async {
    final directory = await _legacyCacheDirectory();
    final name = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    return File('${directory.path}/$name.json');
  }

  // ===== key 命名规范 =====
  // 首页（匿名可访问，登出不清理）：cache_home
  // 歌单详情：cache_playlist_{playlistId}
  // 专辑详情：cache_album_{albumId}
  // 歌手详情：cache_artist_{artistId}
  // 用户信息：cache_user_{userId}
  // 用户歌单列表：cache_user_playlists_{userId}

  /// 用户相关缓存 key 前缀，登出时按前缀清理。
  static const _userCachePrefixes = <String>[
    'cache_user_',
    'cache_playlist_',
    'cache_album_',
    'cache_artist_',
  ];

  /// 读取缓存。无缓存返回 null。
  Future<CacheResult<T>?> read<T>(
    String key, {
    required T Function(Map<String, dynamic> json) decode,
    Duration? ttl = const Duration(hours: 24),
  }) async {
    final file = await _cacheFile(key);
    String? raw;
    try {
      if (file.existsSync()) {
        raw = await file.readAsString();
      } else {
        // One-time migration from the previous temporary-directory location.
        if (_directoryOverride == null) {
          final legacyFile = await _legacyCacheFile(key);
          if (legacyFile.existsSync()) {
            raw = await legacyFile.readAsString();
            await _writeRaw(file, raw);
            await legacyFile.delete();
          }
        }
        if (raw == null) {
          final prefs = await SharedPreferences.getInstance();
          raw = prefs.getString(key);
          if (raw != null) {
            await _writeRaw(file, raw);
            await prefs.remove(key);
          }
        }
      }
      if (raw == null) return null;
      final decoded = await compute(_decodeJson, raw);
      if (decoded is! Map<String, dynamic>) {
        await _deleteIfExists(file);
        return null;
      }
      final payload = decoded[_payloadKey];
      if (payload is! Map<String, dynamic>) {
        await _deleteIfExists(file);
        return null;
      }
      final savedAt = decoded[_savedAtKey];
      // ttl 为 null 表示持久缓存：只要内容可读就永不过期。
      final isStale =
          ttl != null &&
          (savedAt is! num ||
              _now().millisecondsSinceEpoch < savedAt.toInt() ||
              _now().millisecondsSinceEpoch - savedAt.toInt() >=
                  ttl.inMilliseconds);
      unawaited(file.setLastModified(DateTime.now()).catchError((_) {}));
      return CacheResult<T>(
        data: decode(payload),
        isStale: isStale,
        savedAt: savedAt is num
            ? DateTime.fromMillisecondsSinceEpoch(savedAt.toInt())
            : null,
      );
    } catch (_) {
      // Remove unreadable entries so every subsequent read does not repeat failure.
      await _deleteIfExists(file);
      return null;
    }
  }

  /// 写入缓存（记录 savedAt = 当前时间）。
  Future<void> write(String key, Map<String, dynamic> payload) async {
    final refresh = _refreshes[key];
    final generation = _clearGeneration;
    final wrapper = await compute(_encodeJson, {
      _savedAtKey: _now().millisecondsSinceEpoch,
      _payloadKey: payload,
    });
    final file = await _cacheFile(key);
    if (generation != _clearGeneration ||
        (refresh != null && !identical(refresh, _refreshes[key]))) {
      return;
    }
    await _writeRaw(file, wrapper);
    await _maybePrune();
  }

  Future<void> _maybePrune() async {
    final pending = _pruning;
    if (pending != null) return pending;
    if (++_writesSincePrune < 16) return;
    _writesSincePrune = 0;
    final future = _pruneToLimit();
    _pruning = future;
    try {
      await future;
    } finally {
      if (identical(_pruning, future)) _pruning = null;
    }
  }

  Future<void> _pruneToLimit() async {
    final directory = await _cacheDirectory();
    final entries = <({File file, int size, DateTime accessedAt})>[];
    var total = 0;
    await for (final entity in directory.list()) {
      if (entity is! File || !entity.path.endsWith('.json')) continue;
      try {
        final size = await entity.length();
        entries.add((
          file: entity,
          size: size,
          accessedAt: await entity.lastModified(),
        ));
        total += size;
      } catch (_) {
        // Skip a file removed during the scan.
      }
    }
    if (total <= _maxCacheBytes) return;
    entries.sort((a, b) => a.accessedAt.compareTo(b.accessedAt));
    final targetBytes = _maxCacheBytes * 8 ~/ 10;
    for (final entry in entries) {
      if (total <= targetBytes) break;
      try {
        await entry.file.delete();
        total -= entry.size;
      } catch (_) {
        // Leave locked files for a later pruning pass.
      }
    }
  }

  Future<void> _writeRaw(File file, String raw) async {
    final path = file.path;
    final previous = _writes[path];
    final release = Completer<void>();
    _writes[path] = release.future;
    try {
      if (previous != null) await previous;
      await file.parent.create(recursive: true);
      final temporary = File(
        '$path.$_temporaryFileSerial.${DateTime.now().microsecondsSinceEpoch}.tmp',
      );
      _temporaryFileSerial++;
      try {
        await temporary.writeAsString(raw, flush: true);
        await _deleteIfExists(file);
        await temporary.rename(path);
      } catch (_) {
        await _deleteIfExists(temporary);
        rethrow;
      }
    } finally {
      if (identical(_writes[path], release.future)) _writes.remove(path);
      release.complete();
    }
  }

  Future<void> _deleteIfExists(File file) async {
    if (await file.exists()) await file.delete();
  }

  /// 移除单条缓存。
  Future<void> remove(String key) async {
    _refreshes.remove(key);
    _retryAfter.remove(key);
    final file = await _cacheFile(key);
    final pending = _writes[file.path];
    if (pending != null) await pending;
    await _deleteIfExists(file);
    if (_directoryOverride == null) {
      await _deleteIfExists(await _legacyCacheFile(key));
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }

  /// 登出清理：清除用户相关缓存，保留匿名可访问内容（首页 cache_home）。
  Future<void> clearUserCache(String? userId) async {
    _refreshes.clear();
    _retryAfter.clear();
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().toList();
    for (final key in keys) {
      for (final prefix in _userCachePrefixes) {
        if (key.startsWith(prefix)) {
          await prefs.remove(key);
          break;
        }
      }
    }
    final directories = <Directory>[await _cacheDirectory()];
    if (_directoryOverride == null) {
      directories.add(await _legacyCacheDirectory());
    }
    for (final directory in directories) {
      if (!directory.existsSync()) continue;
      await for (final entity in directory.list()) {
        if (entity is! File || !entity.path.endsWith('.json')) continue;
        try {
          final fileName = entity.uri.pathSegments.last.replaceFirst(
            '.json',
            '',
          );
          final padding = '=' * ((4 - fileName.length % 4) % 4);
          final cacheKey = utf8.decode(base64Url.decode('$fileName$padding'));
          if (_userCachePrefixes.any(cacheKey.startsWith) ||
              cacheKey == 'cache_playback_session') {
            await entity.delete();
          }
        } catch (_) {}
      }
    }
    await prefs.remove('cache_playback_session');
    _clearGeneration++;
    notifyListeners();
  }

  /// 获取所有数据缓存的总大小（字节）。
  ///
  /// 遍历 SharedPreferences 中的所有 key，计算以 `cache_` 开头或
  /// 歌单缓存相关 key 的字符串大小（UTF-16 每字符约 2 字节）。
  Future<int> getCacheSize() async {
    final directory = await _cacheDirectory();
    final prefs = await SharedPreferences.getInstance();
    var total = 0;
    await for (final entity in directory.list()) {
      if (entity is File) total += await entity.length();
    }
    for (final key in prefs.getKeys()) {
      if (key.startsWith('cache_') ||
          key.startsWith('ka_music_cached_playlists')) {
        final value = prefs.getString(key);
        if (value != null) {
          total += value.length * 2; // UTF-16 每字符约 2 字节
        }
      }
    }
    return total;
  }

  /// 获取缓存条目数量。
  Future<int> getCacheCount() async {
    final directory = await _cacheDirectory();
    var count = 0;
    await for (final entity in directory.list()) {
      if (entity is File && entity.path.endsWith('.json')) count++;
    }
    final prefs = await SharedPreferences.getInstance();
    return count +
        prefs.getKeys().where((key) => key.startsWith('cache_')).length;
  }

  /// 清除所有数据缓存（保留用户歌单索引等必要数据）。
  Future<void> clearAllCache() async {
    _refreshes.clear();
    _retryAfter.clear();
    await Future.wait(_writes.values.toList());
    final directories = <Directory>[await _cacheDirectory()];
    if (_directoryOverride == null) {
      directories.add(await _legacyCacheDirectory());
    }
    for (final directory in directories) {
      if (directory.existsSync()) await directory.delete(recursive: true);
    }
    final prefs = await SharedPreferences.getInstance();
    final keys = prefs.getKeys().toList();
    for (final key in keys) {
      if (key.startsWith('cache_') ||
          key.startsWith('ka_music_cached_playlists')) {
        await prefs.remove(key);
      }
    }
    _clearGeneration++;
    notifyListeners();
  }

  /// stale-while-revalidate 封装。
  ///
  /// 流程：
  /// 1. 读取缓存 → 若命中，立即 [onData](cached)（首屏优先显示，无感）。
  /// 2. 未过期直接返回，否则后台执行 [fetch]：
  ///    - 成功 → [write] 缓存 → [onData](fresh)（静默刷新界面）。
  ///    - 失败 → 若缓存存在（哪怕过期）则保持不报错（降级）；
  ///      若完全无缓存则调用 [onError]。
  /// 3. [forceRefresh] = true（下拉刷新）时跳过第 1 步的立即返回，
  ///    优先走 fetch，失败再回退缓存。
  Future<void> swr<T>({
    required String key,
    required Duration ttl,
    required Future<T> Function() fetch,
    required T Function(Map<String, dynamic> json) decode,
    required Map<String, dynamic> Function(T data) encode,
    required void Function(T data) onData,
    void Function(Object error)? onError,
    bool forceRefresh = false,
    DateTime? freshSince,
  }) async {
    final cached = await read<T>(key, decode: decode, ttl: ttl);
    if (!forceRefresh && cached != null) {
      onData(cached.data);
      if (!cached.isStale &&
          (freshSince == null ||
              cached.savedAt?.isBefore(freshSince) == false)) {
        return;
      }
    }
    try {
      final fresh = await revalidate<T>(
        key,
        fetch,
        force: forceRefresh,
        publish: (value) => write(key, encode(value)),
      );
      onData(fresh);
    } catch (error) {
      if (cached != null) {
        // 有缓存（哪怕过期）则降级，不报错
        if (forceRefresh) {
          // 强制刷新模式下前面没有立即显示，这里补显示缓存
          onData(cached.data);
        }
      } else {
        // 完全无缓存，回调错误
        onError?.call(error);
      }
    }
  }
}

dynamic _decodeJson(String raw) => jsonDecode(raw);

String _encodeJson(Map<String, dynamic> value) => jsonEncode(value);
