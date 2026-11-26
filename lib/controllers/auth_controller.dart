import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../core/api_client.dart';
import '../models/music_models.dart';
import '../services/cache_service.dart';
import '../services/music_api.dart';
import '../services/playlist_cache_keys.dart';
import '../services/playlist_mutation_serializer.dart';
import '../services/playlist_ordering.dart';
import '../services/vip_background_task.dart';

class AuthController extends ChangeNotifier {
  AuthController(this._api, this._cacheService);

  static const _tokenKey = 'ka_music_token';
  static const _t1Key = 'ka_music_t1';
  static const _sessionIdKey = 'ka_music_session_id';
  static const _userIdKey = 'ka_music_user_id';
  static const _playlistCachePrefix = 'ka_music_cached_playlists';
  static const _playlistEmptyCountPrefix = 'ka_music_playlist_empty_count';
  static const _likedHashesKey = 'ka_music_liked_hashes';
  final MusicApi _api;
  final CacheService _cacheService;
  late final VipBackgroundTask _vipBackgroundTask = VipBackgroundTask(_api);
  late final _playlistOrdering = PlaylistOrdering(_api);
  final _playlistMutations = <String, PlaylistMutationSerializer>{};
  final playlistOrderChanges =
      ValueNotifier<({String userId, String listId, int revision})?>(null);

  bool isRestoring = true;
  bool isLoading = false;
  String? errorMessage;
  LoginSession? session;
  UserProfile? profile;
  List<PlaylistSummary> playlists = const [];
  Future<void> Function()? onLogout;

  final Set<String> _likedHashes = {};

  bool get isLoggedIn => session?.isValid == true;

  bool isLiked(Song song) => _likedHashes.contains(song.hash);

  int get likedCount {
    final playlist = likedPlaylist;
    if (playlist != null && playlist.songCount != null) {
      return playlist.songCount!;
    }
    return _likedHashes.length;
  }

  Future<void> toggleLike(Song song) async {
    final playlist = likedPlaylist;
    if (playlist == null) return;

    final listId = _playlistListId(playlist);
    if (listId == null) return;
    await _serializePlaylistMutation(listId, () async {
      final liked = _likedHashes.contains(song.hash);
      if (liked) {
        await _api.removeFromPlaylist(listId, song);
        _likedHashes.remove(song.hash);
      } else {
        await _api.addToPlaylist(listId, song);
        _likedHashes.add(song.hash);
      }
      await _invalidatePlaylistCache(playlist);
      try {
        await _persistLikedHashes();
      } catch (_) {
        if (liked) {
          _likedHashes.add(song.hash);
        } else {
          _likedHashes.remove(song.hash);
        }
        rethrow;
      }
      notifyListeners();
    });
  }

  PlaylistSummary? get likedPlaylist {
    for (final playlist in playlists) {
      if (playlist.isLikedPlaylist) {
        return playlist;
      }
    }
    return null;
  }

  List<PlaylistSummary> get createdPlaylists {
    return playlists
        .where(
          (playlist) =>
              !playlist.isCollectedAlbum && playlist.isCreatedPlaylist,
        )
        .toList();
  }

  List<PlaylistSummary> get collectedPlaylists {
    return playlists
        .where(
          (playlist) =>
              !playlist.isLikedPlaylist &&
              !playlist.isCollectedAlbum &&
              !playlist.isCreatedPlaylist,
        )
        .toList();
  }

  List<PlaylistSummary> get collectedAlbums {
    return playlists.where((playlist) => playlist.isCollectedAlbum).toList();
  }

  PlaylistSummary? findUserPlaylist(PlaylistSummary playlist) {
    for (final item in playlists) {
      if (item.id == playlist.id ||
          (playlist.listId != null && item.listId == playlist.listId) ||
          (item.sourceGlobalId != null && item.sourceGlobalId == playlist.id) ||
          (playlist.sourceGlobalId != null &&
              item.sourceGlobalId == playlist.sourceGlobalId)) {
        return item;
      }
    }
    return null;
  }

  bool isPlaylistInLibrary(PlaylistSummary playlist) {
    return findUserPlaylist(playlist) != null;
  }

  bool canEditPlaylist(PlaylistSummary playlist) {
    final item = findUserPlaylist(playlist) ?? playlist;
    return item.isCreatedPlaylist;
  }

  PlaylistOrderTarget? playlistOrderTarget(PlaylistSummary playlist) {
    final userId = session?.userId;
    final item = findUserPlaylist(playlist);
    final listId = item?.listId?.trim();
    if (!isLoggedIn ||
        userId == null ||
        userId.isEmpty ||
        item == null ||
        (item.currentUserId != null && item.currentUserId != userId) ||
        item.isCollectedAlbum ||
        item.type == 1 ||
        !(item.isDefault == 2 || item.isCreatedPlaylist) ||
        listId == null ||
        !RegExp(r'^[1-9][0-9]*$').hasMatch(listId)) {
      return null;
    }
    return (
      userId: userId,
      listId: listId,
      apiBase: AppConfig.effectiveBaseUrl,
      sourceRevision: AppConfig.apiSourceRevision.value,
      accountRevision: _api.accountRevision,
    );
  }

  bool _disposed = false;

  bool isPlaylistOrderCurrent(PlaylistOrderTarget target) =>
      !_disposed &&
      isLoggedIn &&
      session?.userId == target.userId &&
      AppConfig.apiSourceRevision.value == target.sourceRevision &&
      _api.accountRevision == target.accountRevision &&
      playlists.any(
        (playlist) =>
            playlist.listId?.trim() == target.listId &&
            playlistOrderTarget(playlist) == target,
      );

  Future<PlaylistOrderSnapshot> loadPlaylistOrder(
    PlaylistOrderTarget target, {
    required bool Function() isActive,
  }) => _playlistOrdering.load(
    target,
    isCurrent: () => isActive() && isPlaylistOrderCurrent(target),
  );

  Future<List<Song>?> readCachedPlaylistOrder(
    PlaylistOrderTarget target,
  ) async {
    final cached = await _cacheService.read(
      PlaylistCacheKeys.cloudOrder(target.userId, target.listId),
      decode: (json) => json,
    );
    final data = cached?.data;
    if (data == null ||
        data['apiBase'] != target.apiBase ||
        !isPlaylistOrderCurrent(target)) {
      return null;
    }
    final songs = data['songs'];
    return songs is List
        ? songs.whereType<Map<String, dynamic>>().map(Song.fromCache).toList()
        : null;
  }

  Future<PlaylistOrderSnapshot> refreshPlaylistOrder(
    PlaylistOrderTarget target, {
    required bool Function() isActive,
  }) => _playlistSerializer(target.listId).run(() async {
    final result = await loadPlaylistOrder(target, isActive: isActive);
    if (isActive() && isPlaylistOrderCurrent(target)) {
      await _cachePlaylistOrder(result);
    }
    return result;
  });

  Future<PlaylistOrderSnapshot> savePlaylistOrder(
    PlaylistSummary playlist,
    PlaylistOrderSnapshot original,
    List<String> draft, {
    required bool Function() isActive,
    PlaylistOrderPending? pending,
  }) {
    final target = original.target;
    final item = findUserPlaylist(playlist) ?? playlist;
    return _playlistSerializer(target.listId).run(() async {
      bool isCurrent() => isActive() && isPlaylistOrderCurrent(target);
      final result = pending == null
          ? await _playlistOrdering.save(
              original,
              draft,
              isCurrent: isCurrent,
              invalidate: () async {
                if (isPlaylistOrderCurrent(target)) {
                  playlistOrderChanges.value = (
                    userId: target.userId,
                    listId: target.listId,
                    revision: (playlistOrderChanges.value?.revision ?? 0) + 1,
                  );
                }
                await _invalidatePlaylistCache(
                  item,
                  orderOwner: (target.userId, target.listId),
                );
              },
            )
          : await _playlistOrdering.confirm(
              original,
              draft,
              accepted: pending.accepted,
              isCurrent: isCurrent,
            );
      if (isCurrent()) await _cachePlaylistOrder(result);
      return result;
    });
  }

  Future<void> _cachePlaylistOrder(PlaylistOrderSnapshot snapshot) async {
    final target = snapshot.target;
    try {
      await _cacheService
          .write(PlaylistCacheKeys.cloudOrder(target.userId, target.listId), {
            'apiBase': target.apiBase,
            'songs': snapshot.songs.map((song) => song.toCache()).toList(),
          });
    } catch (error) {
      debugPrint('无法缓存歌单顺序：$error');
    }
  }

  PlaylistMutationSerializer _playlistSerializer(String listId) =>
      _playlistMutations.putIfAbsent(
        listId.trim(),
        PlaylistMutationSerializer.new,
      );

  Future<void> _serializePlaylistMutation(
    String listId,
    Future<void> Function() action,
  ) {
    final userId = session?.userId;
    final account = _api.accountRevision;
    final source = AppConfig.apiSourceRevision.value;
    return _playlistSerializer(listId).run(() async {
      if (_disposed ||
          session?.userId != userId ||
          _api.accountRevision != account ||
          AppConfig.apiSourceRevision.value != source) {
        throw const PlaylistOrderException('账号或音乐接口已变化，请重试');
      }
      await action();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    playlistOrderChanges.dispose();
    super.dispose();
  }

  Future<void> createPlaylist(String name, {bool private = false}) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return;
    await _run(() async {
      await _api.createPlaylist(trimmed, private: private);
      playlists = await _loadUserPlaylistsWithCache();
    });
  }

  Future<void> collectPlaylist(PlaylistSummary playlist) async {
    await _run(() async {
      await _api.collectPlaylist(
        name: playlist.title,
        globalCollectionId: playlist.id,
      );
      playlists = await _loadUserPlaylistsWithCache();
    });
  }

  Future<void> deleteOrUncollectPlaylist(PlaylistSummary playlist) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    final listId = _playlistListId(target);
    if (listId == null) return;
    await _run(
      () => _serializePlaylistMutation(listId, () async {
        await _api.deletePlaylist(listId);
        await _invalidatePlaylistCache(target);
        playlists = await _loadUserPlaylistsWithCache();
        await _syncLikedSongs();
      }),
    );
  }

  Future<void> addSongToPlaylist(PlaylistSummary playlist, Song song) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    final listId = _playlistListId(target);
    if (listId == null) return;
    await _run(
      () => _serializePlaylistMutation(listId, () async {
        await _api.addToPlaylist(listId, song);
        await _invalidatePlaylistCache(target);
        playlists = await _loadUserPlaylistsWithCache();
        if (target.isLikedPlaylist) {
          _likedHashes.add(song.hash);
          await _persistLikedHashes();
        }
      }),
    );
  }

  Future<void> removeSongFromPlaylist(
    PlaylistSummary playlist,
    Song song,
  ) async {
    final target = findUserPlaylist(playlist) ?? playlist;
    final listId = _playlistListId(target);
    if (listId == null) return;
    await _run(
      () => _serializePlaylistMutation(listId, () async {
        await _api.removeFromPlaylist(listId, song);
        await _invalidatePlaylistCache(target);
        playlists = await _loadUserPlaylistsWithCache();
        if (target.isLikedPlaylist) {
          _likedHashes.remove(song.hash);
          await _persistLikedHashes();
        }
      }),
    );
  }

  Future<void> restore() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final storedUserId = prefs.getString(_userIdKey);
      final restored = LoginSession(
        userId: storedUserId,
        token: prefs.getString(_tokenKey),
        t1: prefs.getString(_t1Key),
        sessionId: prefs.getString(_sessionIdKey),
      );

      if (!restored.isValid) {
        return;
      }

      session = restored;
      _api.setSession(restored);

      try {
        final refreshed = await _api.refreshToken();
        if (storedUserId != null &&
            refreshed.userId != null &&
            storedUserId != refreshed.userId) {
          await _clearSession();
          return;
        }
        session = refreshed;
        _api.setSession(refreshed);
        await prefs.setString(_tokenKey, refreshed.token ?? '');
        await prefs.setString(_t1Key, refreshed.t1 ?? '');
        await prefs.setString(_userIdKey, refreshed.userId ?? '');
      } catch (_) {
        // /login/token failed, continue with stored token
      }

      playlists = await _loadCachedPlaylists();
      await _loadLikedHashes();
      // 先读缓存的用户信息，静默刷新由 refreshProfile 完成
      final cachedProfile = await _cacheService.read<UserProfile>(
        _userCacheKey,
        decode: UserProfile.fromCache,
        ttl: AppConfig.userProfileTtl,
      );
      if (cachedProfile != null) {
        profile = cachedProfile.data;
      }
      // 缓存数据已就绪，立即通知 UI 显示，API 刷新在后台进行
      isRestoring = false;
      notifyListeners();
      await refreshProfile(silent: true);
      _vipBackgroundTask.schedule(session);
    } catch (error) {
      errorMessage = error.toString();
    } finally {
      isRestoring = false;
      notifyListeners();
    }
  }

  String? _playlistListId(PlaylistSummary playlist) {
    if (playlist.listId?.isNotEmpty == true) {
      return playlist.listId;
    }
    if (playlist.id.isNotEmpty) {
      return playlist.id;
    }
    return null;
  }

  Future<void> refreshSession() async {
    if (session == null) return;
    final prefs = await SharedPreferences.getInstance();
    final storedUserId = prefs.getString(_userIdKey);
    try {
      final refreshed = await _api.refreshToken();
      if (storedUserId != null &&
          refreshed.userId != null &&
          storedUserId != refreshed.userId) {
        await _clearSession();
        return;
      }
      session = refreshed;
      _api.setSession(refreshed);
      await prefs.setString(_tokenKey, refreshed.token ?? '');
      await prefs.setString(_t1Key, refreshed.t1 ?? '');
      await prefs.setString(_userIdKey, refreshed.userId ?? '');
    } catch (_) {
      // Refresh failed, continue with existing session
    }
  }

  Future<void> sendCode(String mobile) async {
    await _run(() => _api.sendLoginCode(mobile));
  }

  Future<void> loginWithSession(LoginSession session) async {
    await _run(() async {
      this.session = session;
      _api.setSession(session);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, session.token ?? '');
      await prefs.setString(_t1Key, session.t1 ?? '');
      // session.sessionId 可能为 null（扫码登录），但 ApiClient 内部
      // 已从登录响应 header 保存了后端的 session key，这里也持久化一份。
      await prefs.setString(_sessionIdKey, _api.clientSessionId ?? '');
      await prefs.setString(_userIdKey, session.userId ?? '');

      // 扫码登录返回的 QrLoginStatusResponse 只有 token，缺少 t1。
      // 后续 /user/detail 等接口需要 t1 header 鉴权，否则会失败导致
      // profile/歌单拉取不到。这里先调 /login/token 刷新拿到 t1。
      if (session.t1 == null || session.t1!.isEmpty) {
        try {
          final refreshed = await _api.refreshToken();
          if (refreshed.token != null && refreshed.token!.isNotEmpty) {
            // 合并：保留扫码返回的 nickname/avatar，用刷新结果的 token/t1
            session = LoginSession(
              userId: refreshed.userId ?? session.userId,
              token: refreshed.token,
              t1: refreshed.t1,
              sessionId: _api.clientSessionId,
              nickname: session.nickname,
              avatarUrl: session.avatarUrl,
            );
            this.session = session;
            _api.setSession(session);
            await prefs.setString(_tokenKey, session.token ?? '');
            await prefs.setString(_t1Key, session.t1 ?? '');
            await prefs.setString(_sessionIdKey, _api.clientSessionId ?? '');
            await prefs.setString(_userIdKey, session.userId ?? '');
          }
        } catch (_) {
          // 刷新失败，继续用原 token
        }
      }

      // 用 session 数据构造临时 profile，UI 立即展示用户信息；
      // refreshProfile 成功后会覆盖为完整数据。
      if (session.nickname != null && session.nickname!.isNotEmpty) {
        profile = UserProfile(
          nickname: session.nickname!,
          avatarUrl: session.avatarUrl,
        );
      }

      await refreshProfile(silent: true);
      _vipBackgroundTask.schedule(session);
    });
  }

  Future<PhoneLoginResult?> login(
    String mobile,
    String code, {
    String? userId,
  }) async {
    PhoneLoginResult? result;
    await _run(() async {
      _api.setSession(null);
      result = await _api.loginWithPhone(
        mobile: mobile,
        code: code,
        userId: userId,
      );
      if (result?.requiresUserSelection == true) {
        return;
      }
      final nextSession = result!.session!;
      session = nextSession;
      _api.setSession(nextSession);

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_tokenKey, nextSession.token ?? '');
      await prefs.setString(_t1Key, nextSession.t1 ?? '');
      // nextSession.sessionId 可能为 null，用 ApiClient 实际持有的 session key
      await prefs.setString(_sessionIdKey, _api.clientSessionId ?? '');
      await prefs.setString(_userIdKey, nextSession.userId ?? '');

      await refreshProfile(silent: true);
      _vipBackgroundTask.schedule(session);
    });
    return result;
  }

  Future<void> refreshProfile({bool silent = false}) async {
    await _run(() async {
      profile = await _api.userDetail();
      if (profile != null) {
        await _cacheService.write(_userCacheKey, profile!.toCache());
      }
      playlists = await _loadUserPlaylistsWithCache();
      await _syncLikedSongs();
    }, silent: silent);
  }

  Future<void> logout() async {
    await _run(() async {
      try {
        await _api.logout();
      } finally {
        final prefs = await SharedPreferences.getInstance();
        final cacheKey = _playlistCacheKey;
        final emptyCountKey = _playlistEmptyCountKey;
        session = null;
        profile = null;
        playlists = const [];
        _likedHashes.clear();
        _api.setSession(null);
        await prefs.remove(_tokenKey);
        await prefs.remove(_t1Key);
        await prefs.remove(_sessionIdKey);
        await prefs.remove(_userIdKey);
        await prefs.remove(cacheKey);
        await prefs.remove(emptyCountKey);
        await prefs.remove(_likedHashesKey);
        await _clearSession();
      }
    });
  }

  Future<void> _syncLikedSongs() async {
    final playlist = likedPlaylist;
    if (playlist == null) return;

    try {
      final songs = await _api.playlistSongs(playlist.id, fetchAll: true);
      _likedHashes.clear();
      for (final song in songs) {
        _likedHashes.add(song.hash);
      }
      await _persistLikedHashes();
    } catch (_) {
      await _loadLikedHashes();
    }
  }

  Future<void> _persistLikedHashes() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_likedHashesKey, jsonEncode(_likedHashes.toList()));
  }

  Future<void> _loadLikedHashes() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_likedHashesKey);
    if (raw == null || raw.isEmpty) return;
    try {
      final list = jsonDecode(raw);
      if (list is List) {
        _likedHashes.addAll(list.whereType<String>());
      }
    } catch (_) {}
  }

  Future<void> _invalidatePlaylistCache(
    PlaylistSummary playlist, {
    (String, String)? orderOwner,
  }) async {
    final userId = orderOwner?.$1 ?? session?.userId;
    final listId = orderOwner?.$2 ?? playlist.listId?.trim();
    final keys = {
      ...PlaylistCacheKeys.invalidationKeys(playlist),
      if (userId != null && listId != null)
        PlaylistCacheKeys.cloudOrder(userId, listId),
    };
    for (final key in keys) {
      try {
        await _cacheService.remove(key);
      } catch (_) {
        // A cache invalidation failure must not turn a successful API mutation
        // into a reported mutation failure.
      }
    }
  }

  Future<List<PlaylistSummary>> _loadUserPlaylistsWithCache() async {
    final prefs = await SharedPreferences.getInstance();
    final fetched = await _api.userPlaylists(pageSize: 100);

    if (fetched.isNotEmpty) {
      await prefs.setInt(_playlistEmptyCountKey, 0);
      await _saveCachedPlaylists(fetched);
      return fetched;
    }

    final emptyCount = (prefs.getInt(_playlistEmptyCountKey) ?? 0) + 1;
    await prefs.setInt(_playlistEmptyCountKey, emptyCount);

    final cached = await _loadCachedPlaylists();
    if (cached.isNotEmpty && emptyCount < 2) {
      return cached;
    }

    // 清理旧 key 与 CacheService 索引
    await prefs.remove(_playlistCacheKey);
    await _cacheService.remove(_playlistCacheKeyV2);
    return const [];
  }

  Future<List<PlaylistSummary>> _loadCachedPlaylists() async {
    final cached = await _cacheService.read<List<PlaylistSummary>>(
      _playlistCacheKeyV2,
      decode: (json) => (json['playlists'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PlaylistSummary.fromCache)
          .where((playlist) => playlist.id.isNotEmpty)
          .toList(),
      ttl: AppConfig.userProfileTtl,
    );
    if (cached != null) {
      // V2 已存在，旧缓存只清理一次，不再回退读取。
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_playlistCacheKey);
      return cached.data;
    }

    // 仅为升级用户执行一次旧缓存迁移，成功后立即删除旧 key。
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_playlistCacheKey);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final json = jsonDecode(raw);
      if (json is! List) return const [];
      final playlists = json
          .whereType<Map>()
          .map((item) => PlaylistSummary.fromCache(asMap(item)))
          .where((playlist) => playlist.id.isNotEmpty)
          .toList();
      if (playlists.isNotEmpty) {
        await _cacheService.write(_playlistCacheKeyV2, {
          'playlists': playlists.map((playlist) => playlist.toCache()).toList(),
        });
      }
      await prefs.remove(_playlistCacheKey);
      return playlists;
    } catch (_) {
      // 损坏的旧缓存不应阻塞登录，且不再反复尝试解析。
      await prefs.remove(_playlistCacheKey);
      return const [];
    }
  }

  Future<void> _saveCachedPlaylists(List<PlaylistSummary> playlists) async {
    await _cacheService.write(_playlistCacheKeyV2, {
      'playlists': playlists.map((p) => p.toCache()).toList(),
    });
    // 新缓存写入后清理旧 SharedPreferences key，避免长期双轨存储。
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_playlistCacheKey);
  }

  String get _playlistCacheKey {
    return '${_playlistCachePrefix}_${session?.userId ?? 'default'}';
  }

  String get _playlistEmptyCountKey {
    return '${_playlistEmptyCountPrefix}_${session?.userId ?? 'default'}';
  }

  String get _userCacheKey => 'cache_user_${session?.userId ?? 'default'}';

  String get _playlistCacheKeyV2 =>
      'cache_user_playlists_${session?.userId ?? 'default'}';

  Future<void> _clearSession() async {
    await onLogout?.call();
    final prefs = await SharedPreferences.getInstance();
    session = null;
    profile = null;
    playlists = const [];
    _likedHashes.clear();
    _api.setSession(null);
    await prefs.remove(_tokenKey);
    await prefs.remove(_t1Key);
    await prefs.remove(_userIdKey);
    await prefs.remove(_playlistCacheKey);
    await prefs.remove(_playlistEmptyCountKey);
    await prefs.remove(_likedHashesKey);
    await _cacheService.clearUserCache(null);
    notifyListeners();
  }

  Future<void> _run(
    Future<void> Function() action, {
    bool silent = false,
  }) async {
    if (!silent) {
      isLoading = true;
      errorMessage = null;
      notifyListeners();
    }

    try {
      await action();
      errorMessage = null;
    } catch (error) {
      errorMessage = _errorText(error);
    } finally {
      isLoading = false;
      notifyListeners();
    }
  }

  String _errorText(Object error) {
    if (error is ApiException) {
      return error.message;
    }
    return error.toString();
  }
}
