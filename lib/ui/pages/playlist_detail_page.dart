import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/cache_service.dart';
import '../../services/music_api.dart';
import '../../services/playlist_cache_keys.dart';
import '../../services/playlist_ordering.dart';
import '../widgets/artwork.dart';
import '../widgets/listenable_selector.dart';
import '../widgets/skeleton_box.dart';
import '../widgets/music_formatters.dart';
import '../widgets/mini_player.dart';
import '../widgets/now_playing_badge.dart';
import '../widgets/preparing_indicator.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/toast.dart';
import '../adaptive_layout.dart';
import 'artist_detail_page.dart';
import 'playlist_order_page.dart';

/// 打开歌单详情：竖屏使用整页，横屏从右侧以悬浮面板展开。
void openPlaylistDetail({
  required BuildContext context,
  required MusicApi api,
  required AuthController auth,
  required PlayerController player,
  required CacheService cache,
  required PlaylistSummary playlist,
}) {
  final size = MediaQuery.sizeOf(context);
  if (size.width <= size.height) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => PlaylistDetailPage(
          api: api,
          auth: auth,
          player: player,
          cache: cache,
          playlist: playlist,
        ),
      ),
    );
    return;
  }

  showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭歌单详情',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 260),
    pageBuilder: (dialogContext, _, _) {
      final size = MediaQuery.sizeOf(dialogContext);
      final viewPadding = MediaQuery.viewPaddingOf(dialogContext);
      final availableWidth = (size.width - viewPadding.left - viewPadding.right)
          .clamp(0.0, size.width)
          .toDouble();
      final minWidth = availableWidth < 420 ? availableWidth : 420.0;
      final maxWidth = availableWidth < 820 ? availableWidth : 820.0;
      final width = (availableWidth * .62).clamp(minWidth, maxWidth).toDouble();
      return Align(
        alignment: Alignment.centerRight,
        child: Material(
          color: Theme.of(dialogContext).colorScheme.surface,
          borderRadius: const BorderRadius.horizontal(
            left: Radius.circular(22),
          ),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            width: width,
            height: double.infinity,
            child: PlaylistDetailPage(
              api: api,
              auth: auth,
              player: player,
              cache: cache,
              playlist: playlist,
              sidePanel: true,
            ),
          ),
        ),
      );
    },
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      // RepaintBoundary 把面板内容固定成一个独立图层：滑入期间每帧只改变该
      // 图层的位移（合成器工作），不会因为位移而重新布局或重新光栅化整棵
      // 子树。面板底部有 MiniPlayer 的 BackdropFilter，没有这层边界时滑入
      // 的每一帧都会重做一次 18px 高斯模糊。
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curved),
        child: RepaintBoundary(child: child),
      );
    },
  );
}

class PlaylistDetailPage extends StatefulWidget {
  const PlaylistDetailPage({
    super.key,
    required this.api,
    required this.auth,
    required this.player,
    required this.cache,
    required this.playlist,
    this.sidePanel = false,
  });

  final MusicApi api;
  final AuthController auth;
  final PlayerController player;
  final CacheService cache;
  final PlaylistSummary playlist;

  /// Side-panel routes already have a bounded width. Do not apply the
  /// page-level tablet max-width a second time inside that panel.
  final bool sidePanel;

  @override
  State<PlaylistDetailPage> createState() => _PlaylistDetailPageState();
}

class _PlaylistDetailPageState extends State<PlaylistDetailPage> {
  static const _pageSize = 50;

  /// 歌曲行固定高度：50 封面 + 上下各 9 的 padding = 68。
  ///
  /// 行内是单行标题 + 单行歌手 + 时长，高度不随内容变化，因此可以安全地
  /// 交给 [SliverList] 做定高布局：滚动范围与可见区间先用算术求出，首帧
  /// 只构建真正可见的行，不必「先建再量」。
  static const double _playlistRowExtent = 68;

  final _scrollController = ScrollController();
  final _searchController = TextEditingController();
  final _songs = <Song>[];

  PlaylistSummary? _info;
  var _nextPage = 1;
  var _hasMore = true;
  var _isInitialLoading = true;
  var _isLoadingMore = false;
  String? _errorMessage;
  String? _loadMoreError;
  bool _isMutating = false;
  bool _isSearching = false;
  bool _isLoadingAllSongs = false;
  bool _refreshFullList = false;
  bool _allSongsLoaded = false;
  Future<List<Song>>? _fullSongsFuture;
  int _queueLoadGeneration = 0;
  late int _observedCacheClearGeneration;
  int _cacheEpoch = 0;
  bool _editingCloudOrder = false;
  bool _cloudOrderInvalidated = false;
  String _searchQuery = '';
  _SongSortMode _sortMode = _SongSortMode.defaultOrder;
  int _songsVersion = 0;
  int _filteredSongsVersion = -1;
  String _filteredSongsQuery = '';
  _SongSortMode? _filteredSongsSortMode;
  List<Song> _filteredSongsCache = const [];

  String get _sortModeLabel {
    return switch (_sortMode) {
      _SongSortMode.defaultOrder => '默认排序',
      _SongSortMode.byTitle => '按歌名',
      _SongSortMode.byArtist => '按歌手',
      _SongSortMode.byAlbum => '按专辑',
    };
  }

  Future<void> _showSortSheet(BuildContext context) async {
    const manualOrder = 'manual';
    final selected = await showModalBottomSheet<Object>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        final options = <(Object, String)>[
          (_SongSortMode.defaultOrder, '默认排序'),
          (_SongSortMode.byTitle, '按歌名'),
          (_SongSortMode.byArtist, '按歌手'),
          (_SongSortMode.byAlbum, '按专辑'),
          if (_playlistOrderTarget != null) (manualOrder, '调整歌曲顺序'),
        ];
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '排序方式',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 12),
                Material(
                  color: colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (var i = 0; i < options.length; i++) ...[
                        _SortOptionTile(
                          label: options[i].$2,
                          selected: _sortMode == options[i].$1,
                          onTap: () =>
                              Navigator.of(sheetContext).pop(options[i].$1),
                        ),
                        if (i < options.length - 1)
                          Divider(
                            height: 1,
                            indent: 16,
                            color: colorScheme.outlineVariant.withValues(
                              alpha: .3,
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (!mounted) return;
    if (selected == manualOrder) {
      await _openPlaylistOrder();
    } else if (selected is _SongSortMode && selected != _sortMode) {
      setState(() => _sortMode = selected);
    }
  }

  PlaylistOrderTarget? get _playlistOrderTarget =>
      widget.auth.playlistOrderTarget(widget.playlist) ??
      widget.auth.playlistOrderTarget(_currentPlaylist);

  Future<void> _openPlaylistOrder() async {
    final target = _playlistOrderTarget;
    if (target == null || _editingCloudOrder) return;
    final playlist = _libraryPlaylist;
    _editingCloudOrder = true;
    try {
      final result = await Navigator.of(context, rootNavigator: true)
          .push<PlaylistOrderSnapshot>(
            MaterialPageRoute(
              builder: (_) => PlaylistOrderPage(
                title: playlist.title,
                load: (isActive) =>
                    widget.auth.loadPlaylistOrder(target, isActive: isActive),
                save: (snapshot, draft, isActive, pending) =>
                    widget.auth.savePlaylistOrder(
                      playlist,
                      snapshot,
                      draft,
                      isActive: isActive,
                      pending: pending,
                    ),
              ),
            ),
          );
      if (mounted &&
          result != null &&
          widget.auth.isPlaylistOrderCurrent(result.target)) {
        _applyCloudOrder(result.songs, showDefaultOrder: true);
        _cloudOrderInvalidated = false;
        Toast.success('顺序已保存到酷狗');
      }
    } finally {
      _editingCloudOrder = false;
      if (mounted && _cloudOrderInvalidated) {
        _cloudOrderInvalidated = false;
        unawaited(_loadInitial());
      }
    }
  }

  void _applyCloudOrder(List<Song> songs, {bool showDefaultOrder = false}) {
    _invalidateLoading();
    setState(() {
      if (showDefaultOrder) _sortMode = _SongSortMode.defaultOrder;
      _songs
        ..clear()
        ..addAll(songs);
      _songsVersion++;
      _allSongsLoaded = true;
      _hasMore = false;
      _isInitialLoading = false;
      _errorMessage = null;
    });
  }

  void _handlePlaylistOrderChange() {
    final change = widget.auth.playlistOrderChanges.value;
    final target = _playlistOrderTarget;
    if (change == null ||
        target == null ||
        change.userId != target.userId ||
        change.listId != target.listId) {
      return;
    }
    if (_editingCloudOrder) {
      _invalidateLoading();
      _hasMore = false;
      _cloudOrderInvalidated = true;
    } else {
      unawaited(_loadInitial());
    }
  }

  bool get _isAlbum => widget.playlist.isCollectedAlbum;

  Duration get _cacheTtl {
    final item = widget.auth.findUserPlaylist(widget.playlist);
    return PlaylistCacheKeys.ttl(
      item ?? widget.playlist,
      inLibrary: item != null,
    );
  }

  @override
  void initState() {
    super.initState();
    _observedCacheClearGeneration = widget.cache.clearGeneration;
    widget.cache.addListener(_handleCacheChange);
    widget.auth.playlistOrderChanges.addListener(_handlePlaylistOrderChange);
    _scrollController.addListener(_maybeLoadMore);
    _loadInitial();
  }

  void _handleCacheChange() {
    final generation = widget.cache.clearGeneration;
    if (generation == _observedCacheClearGeneration) return;
    _observedCacheClearGeneration = generation;
    if (!mounted) return;
    _loadInitial();
  }

  void _invalidateLoading() {
    _cacheEpoch++;
    _queueLoadGeneration++;
    _fullSongsFuture = null;
    _allSongsLoaded = false;
    _isLoadingAllSongs = false;
    _isLoadingMore = false;
    _loadMoreError = null;
    _filteredSongsVersion = -1;
  }

  @override
  void dispose() {
    _queueLoadGeneration++;
    _cacheEpoch++;
    widget.cache.removeListener(_handleCacheChange);
    widget.auth.playlistOrderChanges.removeListener(_handlePlaylistOrderChange);
    _scrollController
      ..removeListener(_maybeLoadMore)
      ..dispose();
    _searchController.dispose();
    super.dispose();
  }

  List<Song> get _filteredSongs {
    if (_filteredSongsVersion == _songsVersion &&
        _filteredSongsQuery == _searchQuery &&
        _filteredSongsSortMode == _sortMode) {
      return _filteredSongsCache;
    }
    List<Song> list;
    if (_searchQuery.isEmpty) {
      list = List<Song>.of(_songs);
    } else {
      final q = _searchQuery.toLowerCase();
      list = _songs.where((song) {
        return song.title.toLowerCase().contains(q) ||
            song.artist.toLowerCase().contains(q) ||
            (song.albumName?.toLowerCase().contains(q) ?? false);
      }).toList();
    }

    switch (_sortMode) {
      case _SongSortMode.byTitle:
        list.sort((a, b) => a.title.compareTo(b.title));
        break;
      case _SongSortMode.byArtist:
        list.sort((a, b) => a.artist.compareTo(b.artist));
        break;
      case _SongSortMode.byAlbum:
        list.sort((a, b) => (a.albumName ?? '').compareTo(b.albumName ?? ''));
        break;
      case _SongSortMode.defaultOrder:
        break;
    }
    _filteredSongsVersion = _songsVersion;
    _filteredSongsQuery = _searchQuery;
    _filteredSongsSortMode = _sortMode;
    _filteredSongsCache = List<Song>.unmodifiable(list);
    return _filteredSongsCache;
  }

  void _toggleSearch() {
    setState(() {
      _isSearching = !_isSearching;
      if (!_isSearching) {
        _searchQuery = '';
        _searchController.clear();
      }
    });
    if (_isSearching && !_allSongsLoaded) {
      _loadAllSongs();
    }
  }

  Future<List<Song>> _loadAllSongs({bool Function()? shouldCancel}) async {
    if (_allSongsLoaded) return List<Song>.of(_songs);
    final pending = _fullSongsFuture;
    if (pending != null) return pending;
    final future = _loadAllSongsImpl(shouldCancel: shouldCancel);
    _fullSongsFuture = future;
    try {
      return await future;
    } finally {
      if (identical(_fullSongsFuture, future)) _fullSongsFuture = null;
    }
  }

  Future<List<Song>> _loadAllSongsImpl({bool Function()? shouldCancel}) async {
    if (shouldCancel?.call() == true) return List<Song>.of(_songs);
    final epoch = _cacheEpoch;
    bool isCurrent() =>
        mounted &&
        !_disposedForCacheEpoch(epoch) &&
        shouldCancel?.call() != true;

    if (_isLoadingAllSongs) return List<Song>.of(_songs);
    setState(() => _isLoadingAllSongs = true);
    List<Song>? cachedSongs;
    void applySongs(List<Song> allSongs) {
      if (!isCurrent()) return;
      setState(() {
        final isCurrentPrefix =
            _songs.length <= allSongs.length &&
            List.generate(
              _songs.length,
              (index) => index,
            ).every((index) => _songs[index].hash == allSongs[index].hash);
        if (isCurrentPrefix) {
          _songs.addAll(allSongs.skip(_songs.length));
        } else {
          _songs
            ..clear()
            ..addAll(allSongs);
        }
        _songsVersion++;
        _allSongsLoaded = true;
        _hasMore = false;
        _isLoadingAllSongs = false;
      });
    }

    try {
      final id = _isAlbum
          ? (widget.playlist.albumId ?? widget.playlist.id)
          : widget.playlist.id;
      final fullCacheKey = PlaylistCacheKeys.fullSongs(widget.playlist);
      final fullCached = await widget.cache.read<Map<String, dynamic>>(
        fullCacheKey,
        decode: (json) => json,
        ttl: _cacheTtl,
      );
      if (!isCurrent()) return List<Song>.of(_songs);
      if (fullCached != null) {
        cachedSongs = (fullCached.data['songs'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .map(Song.fromCache)
            .where((song) => song.hash.isNotEmpty)
            .toList();
      }

      final candidateSongs = cachedSongs;
      final cachedMatchesCurrentPrefix =
          candidateSongs != null &&
          _songs.length <= candidateSongs.length &&
          List.generate(
            _songs.length,
            (index) => index,
          ).every((index) => _songs[index].hash == candidateSongs[index].hash);
      List<Song> allSongs;
      if (!_refreshFullList &&
          cachedSongs != null &&
          !fullCached!.isStale &&
          cachedMatchesCurrentPrefix &&
          (_currentPlaylist.songCount == null ||
              cachedSongs.length == _currentPlaylist.songCount)) {
        allSongs = cachedSongs;
      } else {
        final api = widget.api;
        final album = _isAlbum;
        allSongs = await widget.cache.revalidate<List<Song>>(
          fullCacheKey,
          () async {
            if (!album) {
              return api.playlistSongs(
                id,
                fetchAll: true,
                shouldCancel: shouldCancel,
              );
            }
            final songs = <Song>[];
            var page = 1;
            const pageSize = 200;
            while (shouldCancel?.call() != true) {
              final result = await api.albumSongPage(
                id,
                page: page,
                pageSize: pageSize,
              );
              songs.addAll(result.songs);
              if (result.rawItemCount < pageSize) break;
              page++;
            }
            return songs;
          },
          force: _refreshFullList,
        );
        if (!isCurrent()) {
          if (mounted && epoch == _cacheEpoch) {
            setState(() => _isLoadingAllSongs = false);
          }
          return allSongs;
        }
        _refreshFullList = false;
        await widget.cache.write(fullCacheKey, {
          'songs': allSongs.map((s) => s.toCache()).toList(),
        });
      }
      if (!isCurrent()) {
        if (mounted && epoch == _cacheEpoch) {
          setState(() => _isLoadingAllSongs = false);
        }
        return allSongs;
      }
      applySongs(allSongs);
      return allSongs;
    } catch (_) {
      if (cachedSongs != null && isCurrent()) {
        applySongs(cachedSongs);
        return cachedSongs;
      }
      if (mounted && epoch == _cacheEpoch) {
        setState(() => _isLoadingAllSongs = false);
      }
      return List<Song>.of(_songs);
    }
  }

  List<Song> _queueForImmediatePlayback([Song? selected]) {
    final songs = _filteredSongs;
    if (songs.isEmpty) return const [];
    // 保持歌单原始顺序；点击项通过 queueIndex 定位，不能把点击歌曲旋转到列表首位。
    return songs;
  }

  Future<void> _playFromPlaylist(Song song, List<Song> queue) async {
    final player = widget.player;
    final wasPlayingFm = player.isPersonalFmActive;
    final playback = player.playSong(song, queue: List<Song>.of(queue));
    if (wasPlayingFm) {
      await playback;
      if (!mounted || player.isPersonalFmActive || player.currentSong != song) {
        return;
      }
    }
    _startBackgroundQueueLoad(player.queueRevision);
  }

  void _startBackgroundQueueLoad(int expectedRevision) {
    if (_searchQuery.isEmpty && !_allSongsLoaded) {
      final generation = ++_queueLoadGeneration;
      final epoch = _cacheEpoch;
      final task =
          _loadAllSongs(
            shouldCancel: () =>
                !mounted ||
                epoch != _cacheEpoch ||
                generation != _queueLoadGeneration ||
                widget.player.queueRevision != expectedRevision,
          ).then((_) async {
            if (mounted &&
                epoch == _cacheEpoch &&
                generation == _queueLoadGeneration &&
                widget.player.queueRevision == expectedRevision) {
              await widget.player.replaceQueue(
                _filteredSongs,
                expectedRevision: expectedRevision,
              );
            }
          });
      widget.player.registerQueueExpansion(task, expectedRevision);
      unawaited(task);
    }
  }

  Future<void> _loadInitial({bool force = false}) async {
    _invalidateLoading();
    _refreshFullList = force;
    final epoch = _cacheEpoch;
    bool isCurrent() => mounted && !_disposedForCacheEpoch(epoch);

    setState(() {
      _isInitialLoading = true;
      _isLoadingMore = false;
      _errorMessage = null;
      _loadMoreError = null;
      _nextPage = 1;
      _hasMore = true;
      _info = null;
      _songs.clear();
      _songsVersion++;
    });

    final orderTarget = _playlistOrderTarget;
    if (orderTarget != null) {
      CacheResult<List<Song>>? cached;
      try {
        cached = await widget.auth.cachedPlaylistOrder(orderTarget);
      } on Exception catch (error) {
        debugPrint('无法读取歌单顺序缓存：$error');
      }
      final cachedOrder = cached?.data;
      if (!isCurrent()) return;
      if (cachedOrder != null &&
          widget.auth.isPlaylistOrderCurrent(orderTarget)) {
        setState(() {
          _info = _libraryPlaylist;
          _songs.addAll(cachedOrder);
          _songsVersion++;
          _allSongsLoaded = true;
          _hasMore = false;
          _isInitialLoading = false;
        });
        final expected = _libraryPlaylist.songCount;
        if (!force &&
            !cached!.isStale &&
            (expected == null || expected == cachedOrder.length)) {
          return;
        }
      }
      try {
        final auth = widget.auth;
        final cloudOrder = await widget.cache.revalidate(
          PlaylistCacheKeys.cloudOrder(orderTarget.userId, orderTarget.listId),
          () => auth.refreshPlaylistOrder(orderTarget, isActive: isCurrent),
          force: force,
        );
        if (!isCurrent()) return;
        if (!widget.auth.isPlaylistOrderCurrent(orderTarget)) {
          unawaited(_loadInitial());
          return;
        }
        _info = _libraryPlaylist;
        _applyCloudOrder(cloudOrder.songs);
        return;
      } catch (_) {
        if (!isCurrent()) return;
        if (!widget.auth.isPlaylistOrderCurrent(orderTarget)) {
          unawaited(_loadInitial());
          return;
        }
        if (cachedOrder != null) return;
        // Older gateways still support the ordinary playlist detail.
      }
    }

    final cache = widget.cache;
    final cacheKey = PlaylistCacheKeys.page(widget.playlist);

    // 先读缓存，命中则立即显示
    CacheResult<Map<String, dynamic>>? cached;
    try {
      cached = await widget.cache.read<Map<String, dynamic>>(
        cacheKey,
        decode: (json) => json,
        ttl: _cacheTtl,
      );
    } catch (_) {}
    if (!isCurrent()) return;
    if (cached != null) {
      final cacheData = cached.data;
      final infoJson = cacheData['info'];
      setState(() {
        if (infoJson is Map<String, dynamic>) {
          _info = PlaylistSummary.fromCache(infoJson);
        }
        _songs.clear();
        _songs.addAll(
          (cacheData['songs'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(Song.fromCache)
              .toList(),
        );
        _songsVersion++;
        _nextPage = 2;
        _hasMore =
            (cacheData['hasMore'] as bool?) ??
            (_songs.length >= _pageSize &&
                _songs.length < (_currentPlaylist.songCount ?? 1 << 31));
        _isInitialLoading = false;
      });
      final expected = widget.auth.findUserPlaylist(widget.playlist)?.songCount;
      if (!force &&
          !cached.isStale &&
          (expected == null || expected == _currentPlaylist.songCount)) {
        return;
      }
    }

    try {
      final api = widget.api;
      final item = widget.playlist;
      final album = _isAlbum;
      bool hasMore(PlaylistSummary info, SongPage page) =>
          page.rawItemCount == _pageSize &&
          page.songs.length < (info.songCount ?? 1 << 31);
      final (info, page) = await widget.cache
          .revalidate<(PlaylistSummary, SongPage)>(
            cacheKey,
            () async {
              if (album) {
                return (
                  item,
                  await api.albumSongPage(
                    item.albumId ?? item.id,
                    page: 1,
                    pageSize: _pageSize,
                  ),
                );
              }
              final results = await Future.wait([
                api.playlistInfo(item.id),
                api.playlistSongPage(item.id, page: 1, pageSize: _pageSize),
              ]);
              return (results[0] as PlaylistSummary, results[1] as SongPage);
            },
            force: force,
            publish: (result) => cache.write(cacheKey, {
              'info': result.$1.toCache(),
              'songs': result.$2.songs.map((song) => song.toCache()).toList(),
              'hasMore': hasMore(result.$1, result.$2),
            }),
          );
      if (!isCurrent() || _allSongsLoaded) return;
      setState(() {
        _info = info;
        if (!_listEquals(_songs, page.songs)) {
          _songs
            ..clear()
            ..addAll(page.songs);
          _songsVersion++;
        }
        _nextPage = 2;
        _hasMore = hasMore(info, page);
        _isInitialLoading = false;
      });
    } catch (error) {
      if (!isCurrent()) return;
      if (cached != null) {
        // 有缓存数据，保持不报错（降级）
        return;
      }
      setState(() {
        _errorMessage = error.toString();
        _isInitialLoading = false;
      });
    }
  }

  bool _disposedForCacheEpoch(int epoch) => epoch != _cacheEpoch;

  void _maybeLoadMore() {
    if (!_scrollController.hasClients ||
        !_hasMore ||
        _isInitialLoading ||
        _isLoadingMore) {
      return;
    }

    final position = _scrollController.position;
    if (position.extentAfter < 520) {
      _loadMore();
    }
  }

  /// 封面更新也需要替换缓存中的歌曲。
  bool _listEquals(List<Song> a, List<Song> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].hash != b[i].hash || a[i].coverUrl != b[i].coverUrl) {
        return false;
      }
    }
    return true;
  }

  Future<void> _loadMore() async {
    if (_isLoadingMore || !_hasMore) return;
    final epoch = _cacheEpoch;

    setState(() {
      _isLoadingMore = true;
      _loadMoreError = null;
    });

    try {
      if (await widget.cache.offline) {
        if (mounted && epoch == _cacheEpoch) {
          await _loadAllSongs();
          if (mounted && epoch == _cacheEpoch) {
            setState(() {
              _isLoadingMore = false;
              _hasMore = false;
            });
          }
        }
        return;
      }
      if (!mounted || epoch != _cacheEpoch) return;
      final songPage = _isAlbum
          ? await widget.api.albumSongPage(
              widget.playlist.albumId ?? widget.playlist.id,
              page: _nextPage,
              pageSize: _pageSize,
            )
          : await widget.api.playlistSongPage(
              widget.playlist.id,
              page: _nextPage,
              pageSize: _pageSize,
            );
      if (!mounted || epoch != _cacheEpoch) return;

      setState(() {
        final songs = songPage.songs;
        _songs.addAll(songs);
        _songsVersion++;
        _nextPage++;
        _hasMore =
            songPage.rawItemCount == _pageSize &&
            _songs.length < (_currentPlaylist.songCount ?? 1 << 31);
        _isLoadingMore = false;
      });
    } catch (error) {
      if (!mounted || epoch != _cacheEpoch) return;
      setState(() {
        _loadMoreError = error.toString();
        _isLoadingMore = false;
      });
    }
  }

  PlaylistSummary get _currentPlaylist => _info ?? widget.playlist;

  Widget _buildHeader() {
    final info = _currentPlaylist;
    if (!widget.playlist.isLikedPlaylist) {
      return _HeroHeader(info: info, coverUrl: info.coverUrl);
    }

    final trackCover = firstPlaylistSongCover(_songs);
    return ListenableSelector<AuthController, String?>(
      listenable: widget.auth,
      selector: (_, auth) => auth.likedPlaylist?.id == widget.playlist.id
          ? auth.likedCoverUrl ?? trackCover
          : trackCover ?? info.coverUrl,
      builder: (_, coverUrl) => _HeroHeader(info: info, coverUrl: coverUrl),
    );
  }

  PlaylistSummary get _libraryPlaylist {
    return widget.auth.findUserPlaylist(_currentPlaylist) ?? _currentPlaylist;
  }

  bool get _isInLibrary => widget.auth.isPlaylistInLibrary(_currentPlaylist);

  bool get _canEdit => widget.auth.canEditPlaylist(_currentPlaylist);

  Future<void> _collectPlaylist() async {
    if (_isAlbum) return;
    await _runMutation(() => widget.auth.collectPlaylist(_currentPlaylist));
  }

  Future<void> _deleteOrUncollectPlaylist() async {
    final target = _libraryPlaylist;
    final title = target.isCollectedAlbum
        ? '取消收藏专辑'
        : target.isCreatedPlaylist
        ? '删除歌单'
        : '取消收藏';
    final message = target.isCollectedAlbum
        ? '确定要取消收藏这个专辑吗？'
        : target.isCreatedPlaylist
        ? '确定要删除这个歌单吗？'
        : '确定要取消收藏这个歌单吗？';
    final confirmed = await _confirm(title: title, message: message);
    if (confirmed != true) return;

    await _runMutation(() => widget.auth.deleteOrUncollectPlaylist(target));
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  Future<void> _removeSong(Song song) async {
    final confirmed = await _confirm(title: '删除歌曲', message: '从当前歌单删除这首歌？');
    if (confirmed != true) return;
    await _runMutation(() async {
      await widget.auth.removeSongFromPlaylist(_libraryPlaylist, song);
      if (mounted) {
        setState(() {
          _songs.removeWhere((item) => item.id == song.id);
          _songsVersion++;
        });
      }
    });
  }

  Future<void> _addSongToPlaylist(Song song) async {
    await showAddToPlaylistSheet(
      context: context,
      auth: widget.auth,
      song: song,
    );
  }

  void _openArtist(Song song) {
    final artist = song.artists.firstWhere(
      (a) => a.name.isNotEmpty,
      orElse: () => const ArtistRef(id: '', name: ''),
    );
    if (artist.name.isEmpty) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistDetailPage(
          api: widget.api,
          auth: widget.auth,
          artist: artist,
          player: widget.player,
        ),
      ),
    );
  }

  /// 分享歌单：将歌单信息与歌曲列表复制到剪贴板。
  void _sharePlaylist() {
    final info = _currentPlaylist;
    final songs = _songs;
    final buffer = StringBuffer();
    buffer.writeln('🎵 ${info.title}');
    if (info.subtitle != null && info.subtitle!.trim().isNotEmpty) {
      buffer.writeln('by ${info.subtitle}');
    }
    buffer.writeln('共 ${songs.length} 首');
    buffer.writeln('---');
    for (var i = 0; i < songs.length; i++) {
      final song = songs[i];
      buffer.writeln('${i + 1}. ${song.title} - ${song.artist}');
    }
    Clipboard.setData(ClipboardData(text: buffer.toString()));
    Toast.success('歌单信息已复制到剪贴板');
  }

  /// 显示歌单操作 BottomSheet（收藏/删除/取消收藏）。
  void _showPlaylistActionSheet() {
    final options = <_ActionOption>[
      _ActionOption(
        icon: Icons.refresh_rounded,
        title: _isAlbum ? '刷新专辑' : '刷新歌单',
        onTap: () => _loadInitial(force: true),
      ),
    ];
    if (!_isAlbum && !_isInLibrary) {
      options.add(
        _ActionOption(
          icon: Icons.bookmark_add_outlined,
          title: '收藏歌单',
          onTap: _collectPlaylist,
        ),
      );
    }
    if (_isInLibrary && !_libraryPlaylist.isLikedPlaylist) {
      final isAlbum = _libraryPlaylist.isCollectedAlbum;
      final isCreated = _libraryPlaylist.isCreatedPlaylist;
      options.add(
        _ActionOption(
          icon: isCreated
              ? Icons.delete_outline_rounded
              : Icons.bookmark_remove_outlined,
          title: isAlbum
              ? '取消收藏专辑'
              : isCreated
              ? '删除歌单'
              : '取消收藏',
          danger: isCreated,
          onTap: _deleteOrUncollectPlaylist,
        ),
      );
    }

    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Theme.of(context).colorScheme.surface,
      builder: (sheetContext) {
        final colorScheme = Theme.of(sheetContext).colorScheme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '歌单操作',
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                const SizedBox(height: 12),
                Material(
                  color: colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (var i = 0; i < options.length; i++) ...[
                        _ActionOptionTile(option: options[i]),
                        if (i < options.length - 1)
                          Divider(
                            height: 1,
                            indent: 58,
                            color: colorScheme.outlineVariant.withValues(
                              alpha: .3,
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  /// 通过歌单 ID 导入并打开歌单详情。
  /// 公开静态 API，供外部调用。
  // ignore: unused_element
  static Future<void> importPlaylistById({
    required BuildContext context,
    required MusicApi api,
    required AuthController auth,
    required PlayerController player,
    required CacheService cache,
    required String playlistId,
  }) async {
    Toast.info('正在导入歌单...');
    try {
      final info = await api.playlistInfo(playlistId);
      if (!context.mounted) return;
      openPlaylistDetail(
        context: context,
        api: api,
        auth: auth,
        player: player,
        cache: cache,
        playlist: info,
      );
    } catch (e) {
      if (context.mounted) Toast.error('导入失败：$e');
    }
  }

  Future<void> _runMutation(Future<void> Function() action) async {
    if (_isMutating) return;
    setState(() => _isMutating = true);
    try {
      await action();
      if (widget.auth.errorMessage != null) {
        throw Exception(widget.auth.errorMessage);
      }
      Toast.success('操作完成');
    } catch (error) {
      Toast.error('操作失败：$error');
    } finally {
      if (mounted) {
        setState(() => _isMutating = false);
      }
    }
  }

  Future<bool?> _confirm({required String title, required String message}) {
    return showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('确定'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewPaddingOf(context).bottom;

    return Scaffold(
      extendBody: true,
      body: AdaptiveContentPadding(
        constrain: !widget.sidePanel,
        child: Stack(
          children: [
            CustomScrollView(
              controller: _scrollController,
              slivers: [
                SliverAppBar(
                  pinned: true,
                  stretch: !_isSearching,
                  expandedHeight: _isSearching ? 0 : 198,
                  surfaceTintColor: Colors.transparent,
                  // 头部渐变顶部为半透明 primary，收缩后若 toolbar 无不透明背景，
                  // 列表内容会透过与标题/操作按钮重叠。这里用 scaffoldBackgroundColor
                  // 作为不透明底色（与头部渐变底部一致，过渡自然），展开态被 _HeroHeader 覆盖。
                  backgroundColor: Theme.of(context).scaffoldBackgroundColor,
                  title: _isSearching
                      ? TextField(
                          controller: _searchController,
                          autofocus: true,
                          onChanged: (value) =>
                              setState(() => _searchQuery = value),
                          decoration: InputDecoration(
                            hintText: _isLoadingAllSongs
                                ? '正在加载全部歌曲…'
                                : '搜索歌曲名或歌手名',
                            border: InputBorder.none,
                            hintStyle: TextStyle(
                              color: Theme.of(
                                context,
                              ).colorScheme.onSurfaceVariant,
                            ),
                          ),
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      : Text(
                          (_info ?? widget.playlist).title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                  actions: [
                    if (!_isSearching) ...[
                      IconButton(
                        tooltip: '搜索',
                        onPressed: _toggleSearch,
                        icon: const Icon(Icons.search_rounded),
                      ),
                      IconButton(
                        tooltip: '分享',
                        onPressed: _sharePlaylist,
                        icon: const Icon(Icons.share_rounded),
                      ),
                      if (_isMutating)
                        const Padding(
                          padding: EdgeInsets.only(right: 16),
                          child: Center(
                            child: SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(
                                strokeWidth: 2.2,
                              ),
                            ),
                          ),
                        )
                      else
                        IconButton(
                          tooltip: '更多',
                          onPressed: _showPlaylistActionSheet,
                          icon: const Icon(Icons.more_vert_rounded),
                        ),
                    ] else
                      IconButton(
                        tooltip: '关闭搜索',
                        onPressed: _toggleSearch,
                        icon: const Icon(Icons.close_rounded),
                      ),
                  ],
                  flexibleSpace: _isSearching
                      ? null
                      : FlexibleSpaceBar(
                          stretchModes: const [StretchMode.zoomBackground],
                          background: _buildHeader(),
                        ),
                ),
                if (_isInitialLoading)
                  const _PlaylistDetailSkeleton()
                else if (_errorMessage case final message?)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: _DetailError(
                      title: _isAlbum ? '专辑加载失败' : '歌单加载失败',
                      message: message,
                      onRetry: () => _loadInitial(force: true),
                    ),
                  )
                else ...[
                  SliverToBoxAdapter(
                    child: _Actions(
                      count: _info?.songCount ?? _songs.length,
                      loadedCount: _songs.length,
                      sortLabel: _sortModeLabel,
                      onSortTap: () => _showSortSheet(context),
                      onPlay: _filteredSongs.isEmpty
                          ? null
                          : () async {
                              final queue = _queueForImmediatePlayback();
                              if (!mounted || queue.isEmpty) return;
                              await _playFromPlaylist(queue.first, queue);
                            },
                      searchQuery: _searchQuery,
                      searchResultCount: _searchQuery.isNotEmpty
                          ? _filteredSongs.length
                          : null,
                    ),
                  ),
                  // 后台补拉完整歌单期间保留列表，仅由 footer 呈现加载态，
                  // 避免整个列表被指示器替换导致滚动位置被重置回开头。
                  if (_searchQuery.isNotEmpty && _filteredSongs.isEmpty)
                    const SliverToBoxAdapter(child: _SearchEmpty())
                  else ...[
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
                      // 定高列表：行高 68 + 分隔 2 = 70，滚动范围与可见区间
                      // 可以先用算术求出，首帧不必「先建再量」。旧写法用
                      // SliverList.separated，没有 itemExtent，每一行都要先
                      // 构建再测量，打开面板的第一帧因此把整屏可见行全跑一遍
                      // build + layout。行内容与间距完全不变。
                      sliver: SliverFixedExtentList(
                        itemExtent: _playlistRowExtent + 2,
                        delegate: SliverChildBuilderDelegate((context, index) {
                          final song = _filteredSongs[index];
                          return Padding(
                            padding: const EdgeInsets.only(bottom: 2),
                            child: _SongRow(
                              song: song,
                              index: index + 1,
                              player: widget.player,
                              canDelete: _canEdit,
                              onTap: () async {
                                final queue = _queueForImmediatePlayback(song);
                                if (!mounted || queue.isEmpty) return;
                                await _playFromPlaylist(song, queue);
                              },
                              onAddToPlaylist: () => _addSongToPlaylist(song),
                              onDelete: () => _removeSong(song),
                              onViewArtist: () => _openArtist(song),
                            ),
                          );
                        }, childCount: _filteredSongs.length),
                      ),
                    ),
                    if (_searchQuery.isEmpty)
                      SliverToBoxAdapter(
                        child: _LoadMoreFooter(
                          hasMore: _hasMore,
                          isLoading: _isLoadingMore || _isLoadingAllSongs,
                          loadingLabel: _isLoadingAllSongs ? '正在加载全部歌曲…' : null,
                          errorMessage: _loadMoreError,
                          onRetry: _loadMore,
                        ),
                      ),
                  ],
                ],
              ],
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: bottomInset + 10,
              child: MiniPlayer(player: widget.player, auth: widget.auth),
            ),
          ],
        ),
      ),
    );
  }
}

/// 歌单操作选项数据。
class _ActionOption {
  const _ActionOption({
    required this.icon,
    required this.title,
    required this.onTap,
    this.danger = false,
  });

  final IconData icon;
  final String title;
  final VoidCallback onTap;
  final bool danger;
}

/// 歌单操作选项条目。
class _ActionOptionTile extends StatelessWidget {
  const _ActionOptionTile({required this.option});

  final _ActionOption option;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final color = option.danger ? colorScheme.error : colorScheme.onSurface;
    return InkWell(
      onTap: () {
        Navigator.of(context).pop();
        option.onTap();
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Icon(option.icon, size: 22, color: color),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                option.title,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _HeroHeader extends StatelessWidget {
  const _HeroHeader({required this.info, required this.coverUrl});

  final PlaylistSummary info;
  final String? coverUrl;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;

    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.primary.withValues(alpha: isDark ? .28 : .18),
            const Color(0xFFDCEEFF).withValues(alpha: isDark ? .08 : .92),
            Theme.of(context).scaffoldBackgroundColor,
          ],
          stops: const [0, .58, 1],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 0, 18, 12),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxWidth < 380;
              final artworkSize = compact ? 90.0 : 102.0;

              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Artwork(url: coverUrl, size: artworkSize, borderRadius: 16),
                  const SizedBox(width: 16),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        Text(
                          info.title,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleLarge
                              ?.copyWith(
                                fontSize: 18,
                                fontWeight: FontWeight.w900,
                                height: 1.05,
                              ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          info.subtitle?.trim().isNotEmpty == true
                              ? info.subtitle!
                              : _detailMeta(info),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodyMedium
                              ?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                        const SizedBox(height: 5),
                        Text(
                          _detailMeta(info),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: colorScheme.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

class _PlaylistDetailSkeleton extends StatelessWidget {
  const _PlaylistDetailSkeleton();

  @override
  Widget build(BuildContext context) {
    return SliverPadding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 118),
      sliver: SliverList.list(
        children: [
          Row(
            children: [
              const SkeletonBox(width: 108, height: 18, radius: 7),
              const Spacer(),
              SkeletonBox(width: 104, height: 40, radius: 20),
            ],
          ),
          const SizedBox(height: 20),
          for (var index = 0; index < 10; index++) ...[
            const _PlaylistSkeletonSongRow(),
            const SizedBox(height: 18),
          ],
        ],
      ),
    );
  }
}

class _PlaylistSkeletonSongRow extends StatelessWidget {
  const _PlaylistSkeletonSongRow();

  @override
  Widget build(BuildContext context) {
    return const Row(
      children: [
        SkeletonBox(width: 50, height: 50, radius: 9),
        SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SkeletonBox(width: double.infinity, height: 16, radius: 6),
              SizedBox(height: 8),
              SkeletonBox(width: 142, height: 14, radius: 6),
            ],
          ),
        ),
        SizedBox(width: 12),
        SkeletonBox(width: 38, height: 14, radius: 6),
        SizedBox(width: 18),
        SkeletonBox(width: 24, height: 24, radius: 12),
      ],
    );
  }
}

class _Actions extends StatelessWidget {
  const _Actions({
    required this.count,
    required this.loadedCount,
    required this.onPlay,
    required this.sortLabel,
    required this.onSortTap,
    this.searchQuery,
    this.searchResultCount,
  });

  final int count;
  final int loadedCount;
  final VoidCallback? onPlay;
  final String? searchQuery;
  final int? searchResultCount;
  final String sortLabel;
  final VoidCallback onSortTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isSearching = searchQuery != null && searchQuery!.isNotEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 12),
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    isSearching
                        ? '搜索结果：$searchResultCount 首'
                        : loadedCount >= count
                        ? '$count 首歌曲'
                        : '已加载 $loadedCount / $count 首',
                    style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                      fontWeight: FontWeight.w700,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (!isSearching) ...[
                  const SizedBox(width: 8),
                  TextButton.icon(
                    onPressed: onSortTap,
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    icon: const Icon(Icons.sort_rounded, size: 16),
                    label: Text(
                      sortLabel,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: colorScheme.primary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (!isSearching)
            FilledButton.icon(
              onPressed: onPlay,
              icon: const Icon(Icons.play_arrow_rounded),
              label: const Text('播放全部'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 18),
                shape: const StadiumBorder(),
              ),
            )
          else if (searchResultCount != null && searchResultCount! > 0)
            FilledButton.icon(
              onPressed: onPlay,
              icon: const Icon(Icons.play_arrow_rounded),
              label: const Text('播放结果'),
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 18),
                shape: const StadiumBorder(),
              ),
            ),
        ],
      ),
    );
  }
}

class _SearchEmpty extends StatelessWidget {
  const _SearchEmpty();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 40, 18, 160),
      child: Column(
        children: [
          Icon(
            Icons.search_off_rounded,
            size: 48,
            color: colorScheme.onSurfaceVariant.withValues(alpha: .5),
          ),
          const SizedBox(height: 12),
          Text(
            '没有找到匹配的歌曲',
            style: Theme.of(context).textTheme.bodyLarge?.copyWith(
              color: colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _LoadMoreFooter extends StatelessWidget {
  const _LoadMoreFooter({
    required this.hasMore,
    required this.isLoading,
    required this.errorMessage,
    required this.onRetry,
    this.loadingLabel,
  });

  final bool hasMore;
  final bool isLoading;
  final String? errorMessage;
  final VoidCallback onRetry;
  final String? loadingLabel;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    if (errorMessage != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 118),
        child: Center(
          child: TextButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('加载失败，点击重试'),
          ),
        ),
      );
    }

    if (isLoading) {
      final label = loadingLabel;
      return Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 118),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox.square(
                dimension: 22,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              ),
              if (label != null) ...[
                const SizedBox(height: 10),
                Text(
                  label,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 8, 18, 118),
      child: Center(
        child: Text(
          hasMore ? '继续下滑加载更多' : '已加载全部',
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

/// 歌曲行真正关心的播放态。
///
/// 歌单详情里每一行都订阅 [PlayerController]，而播放器的 `notifyListeners()`
/// 调用点有数十处（下载进度、歌词、定时器、音量均衡……）。整控制器订阅意味着
/// 任何一次通知都会重建全部可见行。这里只挑出行真正用到的三个字段，
/// 值不变就不重建。
class _SongRowActivity {
  const _SongRowActivity({
    required this.active,
    required this.preparing,
    required this.playing,
  });

  final bool active;
  final bool preparing;
  final bool playing;

  @override
  bool operator ==(Object other) =>
      other is _SongRowActivity &&
      other.active == active &&
      other.preparing == preparing &&
      other.playing == playing;

  @override
  int get hashCode => Object.hash(active, preparing, playing);
}

class _SongRow extends StatelessWidget {
  const _SongRow({
    required this.song,
    required this.index,
    required this.player,
    required this.canDelete,
    required this.onTap,
    required this.onAddToPlaylist,
    required this.onDelete,
    required this.onViewArtist,
  });

  final Song song;
  final int index;
  final PlayerController player;
  final bool canDelete;
  final VoidCallback onTap;
  final VoidCallback onAddToPlaylist;
  final VoidCallback onDelete;
  final VoidCallback onViewArtist;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ListenableSelector<PlayerController, _SongRowActivity>(
      listenable: player,
      selector: (_, player) => _SongRowActivity(
        active: song.hash.isNotEmpty && player.currentSong?.hash == song.hash,
        preparing: player.isPreparingSong(song),
        playing: player.isPlaying,
      ),
      builder: (context, activity) {
        final active = activity.active;
        final preparing = activity.preparing;
        final activeColor = colorScheme.primary;
        return InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
            decoration: BoxDecoration(
              color: active
                  ? activeColor.withValues(alpha: .09)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                SizedBox.square(
                  dimension: 50,
                  child: Stack(
                    children: [
                      Artwork(url: song.coverUrl, size: 50, borderRadius: 9),
                      Positioned(
                        left: 4,
                        top: 4,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: .42),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 1,
                            ),
                            child: Text(
                              '$index',
                              style: Theme.of(context).textTheme.labelSmall
                                  ?.copyWith(
                                    color: Colors.white.withValues(alpha: .78),
                                    fontWeight: FontWeight.w800,
                                    height: 1.1,
                                  ),
                            ),
                          ),
                        ),
                      ),
                      if (active || preparing)
                        Positioned(
                          right: 4,
                          bottom: 4,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: colorScheme.surface.withValues(alpha: .9),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(3),
                              child: preparing
                                  ? PreparingIndicator(
                                      color: activeColor,
                                      size: 14,
                                    )
                                  : NowPlayingBadge(
                                      active: active,
                                      playing: activity.playing,
                                      color: activeColor,
                                      size: 14,
                                    ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        song.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleSmall?.copyWith(
                          color: active ? activeColor : null,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        song.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: active
                              ? activeColor.withValues(alpha: .72)
                              : colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  formatDuration(song.duration),
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: active
                        ? activeColor.withValues(alpha: .72)
                        : colorScheme.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                IconButton(
                  tooltip: '更多',
                  onPressed: () {
                    showSongActionSheet(
                      context: context,
                      song: song,
                      actions: [
                        ...songQueueActions(
                          context: context,
                          player: player,
                          song: song,
                        ),
                        SongSheetAction(
                          icon: Icons.playlist_add_rounded,
                          title: '添加到歌单',
                          onTap: onAddToPlaylist,
                        ),
                        SongSheetAction(
                          icon: Icons.person_rounded,
                          title: '查看歌手',
                          onTap: onViewArtist,
                        ),
                        if (canDelete)
                          SongSheetAction(
                            icon: Icons.delete_outline_rounded,
                            title: '从歌单删除',
                            danger: true,
                            onTap: onDelete,
                          ),
                        if (player.downloadController != null)
                          SongSheetAction(
                            icon: player.downloadController!.isDownloaded(song)
                                ? Icons.download_done_rounded
                                : Icons.download_rounded,
                            title: player.downloadController!.isDownloaded(song)
                                ? '已下载'
                                : '下载',
                            onTap: () => player.downloadController!
                                .downloadWithOptions(song, player.audioQuality),
                          ),
                      ],
                    );
                  },
                  icon: const Icon(Icons.more_horiz_rounded),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _DetailError extends StatelessWidget {
  const _DetailError({
    required this.title,
    required this.message,
    required this.onRetry,
  });

  final String title;
  final String message;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.error_outline_rounded, size: 42),
          const SizedBox(height: 12),
          Text(title, style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 8),
          Text(
            message,
            textAlign: TextAlign.center,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

enum _SongSortMode { defaultOrder, byTitle, byArtist, byAlbum }

class _SortOptionTile extends StatelessWidget {
  const _SortOptionTile({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Expanded(
              child: Text(
                label,
                style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: selected ? colorScheme.primary : null,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
            ),
            if (selected)
              Icon(Icons.check_rounded, size: 20, color: colorScheme.primary),
          ],
        ),
      ),
    );
  }
}

String _detailMeta(PlaylistSummary info) {
  if (info.isCollectedAlbum) {
    if (info.songCount != null) {
      return '${info.songCount} 首歌';
    }
    return '新专辑';
  }
  final parts = <String>[];
  if (info.songCount != null) {
    parts.add('${info.songCount} 首歌');
  }
  if (info.playCount != null) {
    parts.add(formatPlayCount(info.playCount));
  }
  return parts.isEmpty ? '来自 KA Music' : parts.join(' · ');
}
