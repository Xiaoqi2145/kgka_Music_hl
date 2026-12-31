import 'dart:async';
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
  UserProfile? _profile;
  List<PlaylistSummary> _playlists = const [];
  Future<void> Function()? onLogout;

  /// 当前账号资料。
  ///
  /// 内容没变时保留原引用，订阅方据此可以跳过多余重建。
  UserProfile? get profile => _profile;
  set profile(UserProfile? value) {
    final previous = _profile;
    if (identical(previous, value)) return;
    if (previous != null && value != null && previous.sameContent(value)) {
      return;
    }
    _profile = value;
  }

  /// 当前账号的歌单列表。
  ///
  /// 只有内容真的变了才保留新列表，否则维持原引用：订阅方（「我的」页列表、
  /// 快捷卡片、详情页头图）在无关通知下拿到的仍是同一个对象，可以据此跳过多余
  /// 重建。接口每次返回的都是新实例，所以这里按字段逐项比较而不是比引用。
  List<PlaylistSummary> get playlists => _playlists;
  set playlists(List<PlaylistSummary> value) {
    if (_samePlaylists(_playlists, value)) return;
    _playlists = value;
  }

  bool _samePlaylists(List<PlaylistSummary> a, List<PlaylistSummary> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!a[i].sameContent(b[i])) return false;
    }
    return true;
  }

  final Set<String> _likedHashes = {};
  bool _hasLikedSnapshot = false;
  ({(String, int, int) playlist, String? url})? _likedCover;

  /// 正在进行中的「我喜欢」封面拉取。
  ///
  /// 启动时的全量同步、点赞/取消点赞、歌曲排序保存都会触发封面刷新，
  /// 它们拉的是同一份分页列表。同一所有者（歌单 id / 账号版本 / 接口源版本）
  /// 只允许存在一次在途请求，后来者直接复用，避免同一列表被反复翻页。
  ({
    String id,
    int accountRevision,
    int sourceRevision,
    bool fullList,
    Future<void> future,
  })?
  _likedCoverJob;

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
      unawaited(_refreshLikedCover().catchError((Object _) {}));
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

  (String, int, int)? get _likedCoverPlaylist {
    final playlist = likedPlaylist;
    if (playlist == null) return null;
    return (
      playlist.id,
      _api.accountRevision,
      AppConfig.apiSourceRevision.value,
    );
  }

  String? get likedCoverUrl {
    final cover = _likedCover;
    if (cover != null && cover.playlist == _likedCoverPlaylist) {
      return cover.url;
    }
    final playlist = likedPlaylist;
    return playlist?.songCount == 0 ? null : playlist?.coverUrl;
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
  ) async => (await cachedPlaylistOrder(target))?.data;

  Future<CacheResult<List<Song>>?> cachedPlaylistOrder(
    PlaylistOrderTarget target,
  ) async {
    final cached = await _cacheService.read(
      PlaylistCacheKeys.cloudOrder(target.userId, target.listId),
      ttl: target.listId == likedPlaylist?.listId
          ? AppConfig.likedSongsTtl
          : AppConfig.createdPlaylistTtl,
      decode: (json) => json,
    );
    final data = cached?.data;
    if (data == null ||
        data['apiBase'] != target.apiBase ||
        !isPlaylistOrderCurrent(target)) {
      return null;
    }
    final songs = data['songs'];
    if (songs is! List) return null;
    return CacheResult(
      data: songs
          .whereType<Map<String, dynamic>>()
          .map(Song.fromCache)
          .toList(),
      isStale: cached!.isStale,
    );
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
      if (isCurrent()) {
        await _cachePlaylistOrder(result);
        if (isCurrent() && item.isLikedPlaylist) {
          final cover = firstPlaylistSongCover(result.songs);
          if (cover == null && result.songs.isNotEmpty) {
            unawaited(_refreshLikedCover().catchError((Object _) {}));
          } else {
            await _setLikedCover(cover);
          }
        }
      }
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
    _likedCoverJob = null;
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
      await _invalidatePlaylistCache(playlist);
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
        await _syncLikedSongs().catchError((Object _) {});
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
          unawaited(_refreshLikedCover().catchError((Object _) {}));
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
          unawaited(_refreshLikedCover().catchError((Object _) {}));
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

      if (!await _cacheService.offline) {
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
      }

      var listsStale = true;
      playlists = await _loadCachedPlaylists(
        onRead: (stale) => listsStale = stale,
      );
      await _restoreLikedCover(prefs);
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
      await _refreshAccount(
        silent: true,
        force: false,
        needProfile: cachedProfile == null || cachedProfile.isStale,
        needLists: listsStale,
      );
      if (!await _cacheService.offline) {
        _vipBackgroundTask.schedule(session);
      }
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

  Future<void> refreshExpiredAccount() async {
    if (_disposed || !isLoggedIn || isRestoring || isLoading) return;
    final user = session?.userId;
    final profileCache = await _cacheService.read(
      _userCacheKey,
      decode: UserProfile.fromCache,
      ttl: AppConfig.userProfileTtl,
    );
    final lists = await _cacheService.read(
      _playlistCacheKeyV2,
      decode: (json) => json['playlists'] as List,
      ttl: AppConfig.userPlaylistsTtl,
    );
    if (_disposed || !isLoggedIn || session?.userId != user || isLoading) {
      return;
    }
    await _refreshAccount(
      silent: true,
      force: false,
      needProfile:
          profile == null || profileCache == null || profileCache.isStale,
      needLists: lists == null || lists.isStale,
    );
  }

  Future<void> refreshProfile({bool silent = false}) => _refreshAccount(
    silent: silent,
    force: true,
    needProfile: true,
    needLists: true,
  );

  String get _likedSyncKey =>
      'cache_user_liked_sync_${session?.userId}_${likedPlaylist?.id}';

  Future<void> _refreshAccount({
    required bool silent,
    required bool force,
    required bool needProfile,
    required bool needLists,
  }) async {
    final owner = session?.userId;
    final revision = _api.accountRevision;
    bool current() =>
        !_disposed &&
        session?.userId == owner &&
        revision == _api.accountRevision;
    await _run(() async {
      Object? failure;
      Future<void> attempt(Future<void> Function() action) async {
        try {
          await action();
        } catch (error) {
          failure ??= error;
        }
      }

      if (!force && await _cacheService.offline) return;
      if (!current()) return;
      if (needProfile) {
        await attempt(() async {
          final key = _userCacheKey;
          final fresh = await _cacheService.revalidate<UserProfile>(
            key,
            _api.userDetail,
            force: force,
            publish: (value) async {
              if (current()) await _cacheService.write(key, value.toCache());
            },
          );
          if (current()) profile = fresh;
        });
      }
      if (!current()) return;
      if (needLists) {
        await attempt(() async {
          final fresh = await _cacheService.revalidate(
            _playlistCacheKeyV2,
            _loadUserPlaylistsWithCache,
            force: force,
          );
          if (current()) playlists = fresh;
        });
      }
      if (!current()) return;
      if (likedPlaylist != null) {
        final key = _likedSyncKey;
        final stamp = force
            ? null
            : await _cacheService.read(
                key,
                decode: (json) => json['apiBase'],
                ttl: AppConfig.likedSongsTtl,
              );
        if (current() &&
            (stamp == null ||
                stamp.isStale ||
                stamp.data != AppConfig.effectiveBaseUrl ||
                !_hasLikedSnapshot)) {
          await attempt(
            () => _cacheService.revalidate<void>(
              key,
              _syncLikedSongs,
              force: force,
            ),
          );
        }
      }
      if (failure != null &&
          (!silent || (profile == null && playlists.isEmpty))) {
        throw failure!;
      }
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
        _resetLikedCaches();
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

  /// 触发一次「我喜欢」封面刷新，并让后续的同步复用这次在途请求。
  ///
  /// 返回的 Future 只表示「已经有一次刷新在跑」，不保证本次调用真的发了请求：
  /// 同一份歌单已有在途请求时直接复用，避免点赞连点时把整份分页列表拉 N 遍。
  Future<void> _refreshLikedCover() {
    final playlist = likedPlaylist;
    final coverPlaylist = _likedCoverPlaylist;
    if (playlist == null || coverPlaylist == null) {
      return Future<void>.value();
    }
    return _likedCoverRequest(
      playlist.id,
      coverPlaylist,
      (songs) async {
        if (songs.isEmpty) {
          await _setLikedCover(null);
          return;
        }
        final cover = firstPlaylistSongCover(songs);
        await _setLikedCover(cover ?? playlist.coverUrl);
      },
      onPartial: (songs) {
        // 首页数据一到就先上封面，不必等整份列表翻完。
        final cover = firstPlaylistSongCover(songs);
        if (cover != null) unawaited(_setLikedCover(cover));
      },
    );
  }

  /// 全量同步「我喜欢」的歌曲（覆盖点赞哈希）并刷新封面。
  ///
  /// 与 [_refreshLikedCover] 共用同一套在途去重：启动刷新与随后的点赞刷新
  /// 会合并成一次分页拉取，而不是把整份列表拉两遍。
  Future<void> _syncLikedSongs() async {
    final playlist = likedPlaylist;
    final coverPlaylist = _likedCoverPlaylist;
    if (playlist == null || coverPlaylist == null) return;

    await _likedCoverRequest(
      playlist.id,
      coverPlaylist,
      (songs) async {
        if (songs.isEmpty) {
          await _setLikedCover(null);
        } else {
          final cover = firstPlaylistSongCover(songs);
          await _setLikedCover(cover ?? playlist.coverUrl);
        }
        if (coverPlaylist != _likedCoverPlaylist) return;
        _applyLikedSongs(songs);
        final key = _likedSyncKey;
        await _persistLikedHashes();
        if (coverPlaylist == _likedCoverPlaylist) {
          _hasLikedSnapshot = true;
          await _cacheService.write(key, {
            'apiBase': AppConfig.effectiveBaseUrl,
          });
        }
      },
      onPartial: (songs) {
        final cover = firstPlaylistSongCover(songs);
        if (cover != null) unawaited(_setLikedCover(cover));
      },
      fullList: true,
    );
  }

  /// 按需拉取整份「我喜欢」列表，并在 [store] 中处理结果。
  ///
  /// 同一所有者已有在途请求时直接复用，不发新请求。这一层就是启动时的
  /// 全量同步与紧随其后的点赞刷新合并成一次分页拉取的地方。
  Future<void> _likedCoverRequest(
    String playlistId,
    (String, int, int) owner,
    Future<void> Function(List<Song> songs) store, {
    void Function(List<Song> songs)? onPartial,
    bool fullList = false,
  }) {
    if (_disposed || owner != _likedCoverPlaylist) {
      return Future<void>.value();
    }

    final inFlight = _likedCoverJob;
    if (inFlight != null &&
        inFlight.id == playlistId &&
        inFlight.accountRevision == owner.$2 &&
        inFlight.sourceRevision == owner.$3 &&
        (inFlight.fullList || !fullList)) {
      // 只要对方拉的页数不少于自己，就直接搭车：仅取封面的请求可以复用
      // 正在进行的全量拉取，反之则不行（全量需要把整份列表翻完）。
      return inFlight.future;
    }

    final future = _fetchLikedSongs(
      playlistId,
      owner,
      store,
      onPartial: onPartial,
      fullList: fullList,
    );
    final job = (
      id: playlistId,
      accountRevision: owner.$2,
      sourceRevision: owner.$3,
      fullList: fullList,
      future: future,
    );
    _likedCoverJob = job;
    unawaited(
      future
          .whenComplete(() {
            if (identical(_likedCoverJob, job)) _likedCoverJob = null;
          })
          .catchError((Object _) {}),
    );
    return future;
  }

  /// 真正执行分页拉取。
  ///
  /// [fullList] 为 true 时必须把整份列表翻完（调用方要用它覆盖点赞哈希）；
  /// 否则一拿到封面就停，避免为了一个封面把上千首全部拉下来。
  Future<void> _fetchLikedSongs(
    String playlistId,
    (String, int, int) owner,
    Future<void> Function(List<Song> songs) store, {
    void Function(List<Song> songs)? onPartial,
    bool fullList = false,
  }) async {
    const pageSize = 200;
    final songs = <Song>[];
    bool isCurrent() => !_disposed && owner == _likedCoverPlaylist;

    try {
      for (var page = 1; ; page++) {
        if (!isCurrent()) return;
        final result = await _api.playlistSongPage(
          playlistId,
          page: page,
          pageSize: pageSize,
        );
        if (!isCurrent()) return;
        songs.addAll(result.songs);
        if (songs.isNotEmpty) onPartial?.call(List<Song>.unmodifiable(songs));
        if (result.songs.isEmpty || result.rawItemCount < pageSize) break;
        // 只取封面时，首页拿到封面就没有继续翻页的必要。
        if (!fullList && firstPlaylistSongCover(songs) != null) break;
      }
    } catch (_) {
      // 完整同步的失败必须交给缓存层冷却，封面预取则静默保留旧图。
      if (fullList) rethrow;
      return;
    }

    if (!isCurrent()) return;
    await store(songs);
  }

  /// 用一份完整列表覆盖点赞哈希集合，并标记快照已同步。
  void _applyLikedSongs(List<Song> songs) {
    _likedHashes.clear();
    for (final song in songs) {
      _likedHashes.add(song.hash);
    }
  }

  String? get _likedCoverCacheKey {
    final userId = session?.userId;
    return userId == null || userId.isEmpty
        ? null
        : 'cache_user_liked_cover_$userId';
  }

  Future<void> _setLikedCover(String? url, {bool notify = true}) async {
    final playlist = _likedCoverPlaylist;
    if (_disposed || playlist == null) return;
    final cover = (playlist: playlist, url: url);
    if (_likedCover == cover) return;
    _likedCover = cover;
    final key = _likedCoverCacheKey;
    final apiBase = AppConfig.effectiveBaseUrl;
    if (notify) notifyListeners();
    if (key == null) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      if (_disposed ||
          cover != _likedCover ||
          playlist != _likedCoverPlaylist) {
        return;
      }
      await prefs.setString(
        key,
        jsonEncode({'playlistId': playlist.$1, 'apiBase': apiBase, 'url': url}),
      );
    } catch (_) {
      // The cover stays available in memory if the disk write fails.
    }
  }

  Future<void> _restoreLikedCover(SharedPreferences prefs) async {
    final playlist = likedPlaylist;
    final coverPlaylist = _likedCoverPlaylist;
    final key = _likedCoverCacheKey;
    if (playlist == null || coverPlaylist == null || key == null) return;

    try {
      final raw = prefs.getString(key);
      final saved = raw == null
          ? const <String, dynamic>{}
          : asMap(jsonDecode(raw));
      if (saved['playlistId'] == playlist.id &&
          saved['apiBase'] == AppConfig.effectiveBaseUrl &&
          saved.containsKey('url')) {
        _likedCover = (playlist: coverPlaylist, url: asString(saved['url']));
        return;
      }
    } catch (_) {
      // Older versions can still have a cached song order.
    }

    final target = playlistOrderTarget(playlist);
    if (target == null) return;
    try {
      final songs = await readCachedPlaylistOrder(target);
      if (songs == null || coverPlaylist != _likedCoverPlaylist || _disposed) {
        return;
      }
      final cover = firstPlaylistSongCover(songs);
      if (cover != null) await _setLikedCover(cover, notify: false);
    } catch (_) {
      // Normal playlist refresh will recover the cover.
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
        _hasLikedSnapshot = true;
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
    final owner = session?.userId;
    final fetched = await _api.userPlaylists(pageSize: 100);
    if (_disposed || session?.userId != owner) return playlists;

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

    // 已确认的空列表也应享受完整的刷新间隔。
    await _saveCachedPlaylists(const []);
    return const [];
  }

  Future<List<PlaylistSummary>> _loadCachedPlaylists({
    void Function(bool)? onRead,
  }) async {
    final cached = await _cacheService.read<List<PlaylistSummary>>(
      _playlistCacheKeyV2,
      decode: (json) => (json['playlists'] as List? ?? const [])
          .whereType<Map<String, dynamic>>()
          .map(PlaylistSummary.fromCache)
          .where((playlist) => playlist.id.isNotEmpty)
          .toList(),
      ttl: AppConfig.userPlaylistsTtl,
    );
    onRead?.call(cached?.isStale ?? true);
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
    // 成功校验后即使内容不变也要更新 savedAt。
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
    _resetLikedCaches();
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

  /// 清空「我喜欢」相关的内存缓存与在途状态。
  ///
  /// 账号切换后旧的歌单 id / 封面一律不能复用，在途请求的后续写入也会
  /// 因为所有者三元组不匹配而被丢弃。
  void _resetLikedCaches() {
    _likedCover = null;
    _likedCoverJob = null;
    _hasLikedSnapshot = false;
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

    // 静默刷新时记下通知快照：数据没变就不必再通知一遍，
    // 否则冷启动会白跑一整轮歌单列表重建。
    final errorBefore = errorMessage;
    final isLoadingBefore = isLoading;
    final playlistsBefore = _playlists;
    final profileBefore = _profile;

    try {
      await action();
      errorMessage = null;
    } catch (error) {
      errorMessage = _errorText(error);
    } finally {
      isLoading = false;
      final changed =
          !identical(playlistsBefore, _playlists) ||
          !identical(profileBefore, _profile) ||
          errorBefore != errorMessage ||
          isLoadingBefore != isLoading;
      if (changed) notifyListeners();
    }
  }

  String _errorText(Object error) {
    if (error is ApiException) {
      return error.message;
    }
    return error.toString();
  }
}
