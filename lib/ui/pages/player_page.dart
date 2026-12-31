import 'dart:async';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../controllers/auth_controller.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/player_page_layout_controller.dart';
import '../../controllers/theme_controller.dart';
import '../../models/music_models.dart';
import '../adaptive_layout.dart';
import '../widgets/audio_quality_sheet.dart';
import '../widgets/artwork.dart';
import '../widgets/cached_artwork_image.dart';
import '../widgets/play_queue_sheet.dart';
import '../widgets/player_page_actions.dart';
import '../widgets/player_quick_action_bar.dart';
import '../widgets/player_quick_action_editor.dart';
import '../widgets/song_action_sheets.dart';
import '../widgets/toast.dart';
import 'artist_detail_page.dart';
import 'comment_page.dart';

typedef _LyricDisplayMode = LyricDisplayMode;

class PlayerPage extends StatefulWidget {
  const PlayerPage({super.key, required this.player, required this.auth});

  final PlayerController player;
  final AuthController auth;

  @override
  State<PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<PlayerPage> with WidgetsBindingObserver {
  static const _screenChannel = MethodChannel('kgka_music_hl/screen');
  var _appResumed = true;
  bool? _keepScreenOn;
  bool _keepScreenSyncScheduled = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.player.addListener(_syncKeepScreenOn);
    // Tablets on Android 16+ must remain orientation-unlocked. Phones keep
    // the player's existing portrait/landscape playback behavior.
    if (!AdaptiveLayout.isTabletByPlatform()) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.player.removeListener(_syncKeepScreenOn);
    unawaited(_setKeepScreenOn(false));
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

    final isTablet = AdaptiveLayout.isTabletByPlatform();
    if (isTablet) {
      SystemChrome.setPreferredOrientations(const []);
    } else if (ThemeController.instance.landscapeEnabled) {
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
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (_appResumed == resumed) return;
    setState(() => _appResumed = resumed);
    _syncKeepScreenOn();
  }

  void _syncKeepScreenOn() {
    if (!mounted) return;
    final routeCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final enabled = _appResumed && routeCurrent && widget.player.isPlaying;
    if (_keepScreenOn == enabled) return;
    _keepScreenOn = enabled;
    unawaited(_setKeepScreenOn(enabled));
  }

  void _scheduleKeepScreenSync() {
    if (_keepScreenSyncScheduled) return;
    _keepScreenSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _keepScreenSyncScheduled = false;
      if (mounted) _syncKeepScreenOn();
    });
  }

  Future<void> _setKeepScreenOn(bool enabled) async {
    try {
      await _screenChannel.invokeMethod<void>('setKeepScreenOn', enabled);
    } on MissingPluginException {
      // Non-Android targets can ignore this page-level screen setting.
    } on PlatformException {
      // Keeping playback usable is more important than failing the page open.
    }
  }

  @override
  Widget build(BuildContext context) {
    _scheduleKeepScreenSync();
    return TickerMode(
      // The navigator mutes routes covered by an opaque page. A popup only
      // changes isCurrent; the player remains visible beneath its barrier.
      enabled: _appResumed,
      child: AnimatedBuilder(
        animation: widget.player,
        builder: (context, _) {
          final song = widget.player.currentSong;
          if (song == null) {
            return const Scaffold(body: SizedBox.shrink());
          }

          return _PlayerBody(
            player: widget.player,
            auth: widget.auth,
            song: song,
            onClose: () => Navigator.of(context).pop(),
            onQueue: () => showPlayQueueSheet(context, widget.player),
          );
        },
      ),
    );
  }
}

/// 「更多」面板：固定「编辑播放页」入口 + 注册表动作；逐项剔除已渲染到
/// 快捷区的动作。excludeIds 只取「最终真正渲染」的集合。
List<SongSheetAction> _playerMoreActions({
  required BuildContext context,
  required Song song,
  required PlayerController player,
  required AuthController auth,
  required Set<PlayerActionId> excludeIds,
  required VoidCallback onStartEdit,
  bool isGrid = false,
}) {
  final all = buildPlayerActions(
    context: context,
    song: song,
    player: player,
    auth: auth,
    onAudioQuality: () => _showAudioQualityPicker(context, player),
    onLyricPicker: () =>
        showLyricCandidatePicker(context: context, player: player, song: song),
  );
  return <SongSheetAction>[
    SongSheetAction(
      icon: Icons.dashboard_customize_rounded,
      title: '编辑播放页',
      subtitle: isGrid ? null : '自定义快捷区显示哪些控件',
      isGrid: isGrid,
      onTap: onStartEdit,
    ),
    for (final action in all)
      if (!action.core &&
          action.showInMore(isGrid: isGrid) &&
          action.available(player, song) &&
          !excludeIds.contains(action.id))
        playerActionToSheetAction(action, isGrid: isGrid, player: player),
  ];
}

class _PlayerBody extends StatefulWidget {
  const _PlayerBody({
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.onQueue,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final VoidCallback onQueue;

  @override
  State<_PlayerBody> createState() => _PlayerBodyState();
}

Future<void> _showAudioQualityPicker(
  BuildContext context,
  PlayerController player,
) async {
  final quality = await showAudioQualitySheet(
    context: context,
    selected: player.audioQuality,
    title: '播放音质',
  );
  if (quality != null && context.mounted) {
    await _applyAudioQuality(player, quality);
  }
}

Future<void> _applyAudioQuality(
  PlayerController player,
  AudioQuality quality,
) async {
  if (quality == player.audioQuality && quality == player.playbackQuality) {
    return;
  }
  await player.setAudioQuality(quality, reloadCurrent: true);
  if (player.audioQuality != quality) return;
  if (player.playbackQuality != quality) {
    Toast.success(
      '当前播放${player.playbackQuality.tierName}音质，首选音质为${quality.tierName}',
    );
    return;
  }
  Toast.success('已切换到 ${quality.tierName}音质');
}

class _PlayerBodyState extends State<_PlayerBody> {
  final _pageController = PageController();
  var _page = 0;
  var _pageScrolling = false;
  var _lyricFocusRequest = 0;
  bool? _lastSystemUiLandscape;

  // 播放页内可视化编辑态（D4）：草稿只在编辑期间存在，取消/退出即丢弃。
  bool _editing = false;
  List<PlayerActionId>? _draft;
  bool _resetToLegacy = false;
  bool _saving = false;

  bool get _lyricPageActive => _page == 1 && !_pageScrolling;
  bool get _lyricPageVisible => _page == 1 || _pageScrolling;

  @override
  void dispose() {
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _pageController.dispose();
    super.dispose();
  }

  void _startEdit() {
    final controller = PlayerPageLayoutController.instance;
    setState(() {
      _draft = controller.hasCustomized
          ? [...controller.saved]
          : <PlayerActionId>[...kLegacyQuickActions];
      _editing = true;
      _resetToLegacy = false;
    });
  }

  void _onDraftChanged(List<PlayerActionId> next) {
    if (_saving) return;
    setState(() {
      _draft = next;
      _resetToLegacy = false;
    });
  }

  void _cancelEdit() {
    if (_saving) return;
    setState(() {
      _editing = false;
      _draft = null;
      _resetToLegacy = false;
    });
  }

  Future<void> _commitEdit() async {
    if (_saving) return;
    final controller = PlayerPageLayoutController.instance;
    final draft = _draft ?? <PlayerActionId>[];
    setState(() => _saving = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (_resetToLegacy) {
        await controller.resetToDefault(preferences: prefs);
      } else {
        await controller.setQuickActions(draft, preferences: prefs);
      }
      if (!mounted) return;
      _saving = false;
      _cancelEdit();
    } catch (error) {
      if (!mounted) return;
      setState(() => _saving = false);
      Toast.error('快捷动作保存失败，请重试');
    }
  }

  void _resetEdit() {
    if (_saving) return;
    setState(() {
      _draft = <PlayerActionId>[...kLegacyQuickActions];
      _resetToLegacy = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    _syncSystemUi(landscape);

    final layout = PlayerPageLayoutController.instance;
    final allActions = buildPlayerActions(
      context: context,
      song: widget.song,
      player: widget.player,
      auth: widget.auth,
      onAudioQuality: () => _showAudioQualityPicker(context, widget.player),
      onLyricPicker: () => showLyricCandidatePicker(
        context: context,
        player: widget.player,
        song: widget.song,
      ),
    );
    final draft = _draft ?? const <PlayerActionId>[];

    return AnimatedBuilder(
      animation: layout,
      builder: (context, _) => PopScope<Object?>(
        canPop: !_editing,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _editing) _cancelEdit();
        },
        child: AnnotatedRegion<SystemUiOverlayStyle>(
          value: const SystemUiOverlayStyle(
            statusBarIconBrightness: Brightness.light,
            statusBarBrightness: Brightness.light,
          ),
          child: Scaffold(
            backgroundColor: Colors.black,
            body: Stack(
              children: [
                _ArtworkBackground(song: widget.song, player: widget.player),
                // Edge-to-edge is mandatory on API 36. Keep player controls
                // inside the current system-bar/cutout insets in both orientations.
                Positioned.fill(
                  child: SafeArea(
                    child: LayoutBuilder(
                      builder: (context, constraints) {
                        final safeSize = constraints.biggest;
                        final resolution = layout.resolve(
                          size: size,
                          veryTight: safeSize.height < 250,
                          controlWidth: landscape
                              ? _LandscapePlayerContent.controlWidth(safeSize)
                              : 0,
                          player: widget.player,
                          song: widget.song,
                          all: allActions,
                          override: _editing ? draft : null,
                        );
                        return Stack(
                          children: [
                            Column(
                              children: [
                                if (!landscape)
                                  _TopBar(
                                    player: widget.player,
                                    auth: widget.auth,
                                    song: widget.song,
                                    onClose: widget.onClose,
                                    onArtistTap: _openArtist,
                                    excludeIds: resolution.excludeIds,
                                    onStartEdit: _startEdit,
                                    editing: _editing,
                                  ),
                                Expanded(
                                  child: landscape
                                      ? _LandscapePlayerContent(
                                          player: widget.player,
                                          auth: widget.auth,
                                          song: widget.song,
                                          resolution: resolution,
                                          editing: _editing,
                                          onStartEdit: _startEdit,
                                          onClose: widget.onClose,
                                          onQueue: widget.onQueue,
                                          onArtistTap: _openArtist,
                                        )
                                      : NotificationListener<
                                          ScrollNotification
                                        >(
                                          onNotification:
                                              _handlePageScrollNotification,
                                          child: PageView(
                                            controller: _pageController,
                                            allowImplicitScrolling: true,
                                            onPageChanged: (value) =>
                                                _setPageState(page: value),
                                            children: [
                                              TickerMode(
                                                enabled:
                                                    _page == 0 ||
                                                    _pageScrolling,
                                                child: _PosterPlayerPage(
                                                  key: const PageStorageKey(
                                                    'poster-player-page',
                                                  ),
                                                  onLyrics: () => _showPage(1),
                                                  actions: allActions,
                                                  player: widget.player,
                                                  song: widget.song,
                                                  resolution: resolution,
                                                  editing: _editing,
                                                  onQueue: widget.onQueue,
                                                ),
                                              ),
                                              TickerMode(
                                                enabled: _lyricPageVisible,
                                                child: _LyricPlayerPage(
                                                  key: const PageStorageKey(
                                                    'lyric-player-page',
                                                  ),
                                                  player: widget.player,
                                                  song: widget.song,
                                                  focusRequest:
                                                      _lyricFocusRequest,
                                                  isPageActive:
                                                      _lyricPageActive,
                                                  isPageVisible:
                                                      _lyricPageVisible,
                                                  isPageTransitioning:
                                                      _pageScrolling,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                ),
                                if (!landscape) _PageDots(page: _page),
                              ],
                            ),
                            if (_editing)
                              PlayerQuickActionEditor(
                                all: allActions,
                                draft: draft,
                                resolution: resolution,
                                player: widget.player,
                                song: widget.song,
                                onChanged: _onDraftChanged,
                                onCommit: _commitEdit,
                                onCancel: _cancelEdit,
                                onReset: _resetEdit,
                                availableSize: safeSize,
                                landscape: landscape,
                                saving: _saving,
                              ),
                          ],
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _syncSystemUi(bool landscape) {
    if (_lastSystemUiLandscape == landscape) {
      return;
    }
    _lastSystemUiLandscape = landscape;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      // Android 15/16 ignores immersive modes for large screens. Keeping
      // one edge-to-edge policy avoids transient inset changes on rotation.
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    });
  }

  bool _handlePageScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.horizontal) {
      return false;
    }

    if (notification is ScrollStartNotification) {
      _setPageState(scrolling: true);
    } else if (notification is ScrollEndNotification) {
      final page = (_pageController.page ?? _page.toDouble()).round().clamp(
        0,
        1,
      );
      _setPageState(page: page, scrolling: false);
    }
    return false;
  }

  void _showPage(int index) {
    if (!_editing && _pageController.hasClients) {
      _pageController.animateToPage(
        index,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _setPageState({int? page, bool? scrolling}) {
    final wasLyricActive = _lyricPageActive;
    final nextPage = page ?? _page;
    final nextScrolling = scrolling ?? _pageScrolling;

    if (nextPage == _page && nextScrolling == _pageScrolling) {
      return;
    }

    setState(() {
      _page = nextPage;
      _pageScrolling = nextScrolling;
      final nextLyricActive = _page == 1 && !_pageScrolling;
      if (!wasLyricActive && nextLyricActive) {
        _lyricFocusRequest++;
      }
    });
  }

  Future<void> _openArtist(Song song) async {
    if (song.source != SongSource.kugou) {
      Toast.info('其他平台歌曲暂不支持查看歌手');
      return;
    }
    final artists = song.artists;
    if (artists.isEmpty) {
      Toast.info('暂无歌手详情');
      return;
    }

    ArtistRef? selected;
    if (artists.length == 1) {
      selected = artists.first;
    } else {
      selected = await showModalBottomSheet<ArtistRef>(
        context: context,
        showDragHandle: true,
        backgroundColor: Theme.of(context).colorScheme.surface,
        builder: (context) {
          return SafeArea(
            child: ListView.separated(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              itemCount: artists.length,
              separatorBuilder: (_, _) => const SizedBox(height: 4),
              itemBuilder: (context, index) {
                final artist = artists[index];
                return ListTile(
                  leading: CircleAvatar(
                    backgroundImage: artist.avatarUrl == null
                        ? null
                        : NetworkImage(artist.avatarUrl!),
                    child: artist.avatarUrl == null
                        ? const Icon(Icons.person_rounded)
                        : null,
                  ),
                  title: Text(artist.name),
                  onTap: () => Navigator.of(context).pop(artist),
                );
              },
            ),
          );
        },
      );
    }

    if (selected == null || !mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ArtistDetailPage(
          api: widget.player.api,
          auth: widget.auth,
          artist: selected!,
          player: widget.player,
        ),
      ),
    );
  }
}

List<LyricDisplayMode> _availableLyricDisplayModes(List<LyricLine> lyrics) {
  if (lyrics.isEmpty) {
    return const [];
  }

  final modes = <LyricDisplayMode>[];
  final hasTranslation = lyrics.any(
    (line) => line.translation != null && line.translation!.isNotEmpty,
  );
  final hasRomanization = lyrics.any(
    (line) => line.romanization != null && line.romanization!.isNotEmpty,
  );

  if (hasTranslation) {
    modes.add(LyricDisplayMode.lyricsWithTranslation);
  }
  modes.add(LyricDisplayMode.lyricsOnly);
  if (hasRomanization) {
    modes.add(LyricDisplayMode.lyricsWithRomanization);
  }
  return modes;
}

String? _secondaryLyricText(LyricLine line, LyricDisplayMode mode) {
  return switch (mode) {
    LyricDisplayMode.lyricsWithTranslation => line.translation,
    LyricDisplayMode.lyricsWithRomanization => line.romanization,
    LyricDisplayMode.lyricsOnly => null,
  };
}

String _lyricDisplayModeLabel(LyricDisplayMode mode) {
  return switch (mode) {
    _LyricDisplayMode.lyricsWithTranslation => '歌词 + 翻译',
    _LyricDisplayMode.lyricsWithRomanization => '歌词 + 音译',
    _LyricDisplayMode.lyricsOnly => '仅歌词',
  };
}

class _ArtworkBackground extends StatefulWidget {
  const _ArtworkBackground({required this.song, required this.player});

  final Song song;
  final PlayerController player;

  @override
  State<_ArtworkBackground> createState() => _ArtworkBackgroundState();
}

class _ArtworkBackgroundState extends State<_ArtworkBackground>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotationController;

  @override
  void initState() {
    super.initState();
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 40), // 40 seconds for a full rotation
    )..repeat();
  }

  @override
  void dispose() {
    _rotationController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.player.isPlaying) {
      if (!_rotationController.isAnimating) _rotationController.repeat();
    } else if (_rotationController.isAnimating) {
      _rotationController.stop(canceled: false);
    }
    final coverUrl = widget.song.coverUrl;
    final size = MediaQuery.sizeOf(context);
    final maxDim = math.max(size.width, size.height);
    final squareSize = maxDim * 1.5;

    return Stack(
      fit: StackFit.expand,
      children: [
        if (coverUrl != null)
          OverflowBox(
            maxWidth: squareSize,
            maxHeight: squareSize,
            minWidth: squareSize,
            minHeight: squareSize,
            child: ImageFiltered(
              imageFilter: ImageFilter.blur(sigmaX: 34, sigmaY: 34),
              child: RotationTransition(
                turns: _rotationController,
                child: Image(
                  // 与同屏 Artwork 共用磁盘缓存：命中即复用，未命中则共享
                  // 同一次在途下载，离线时也能渲染而不是退化成渐变占位。
                  image: CachedArtworkImage(coverUrl),
                  fit: BoxFit.cover,
                  errorBuilder: (context, error, stackTrace) =>
                      const _FallbackBackground(),
                ),
              ),
            ),
          )
        else
          const _FallbackBackground(),
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [
                Colors.black.withValues(alpha: .32),
                Colors.black.withValues(alpha: .56),
                Colors.black.withValues(alpha: .82),
              ],
            ),
          ),
        ),
        ColoredBox(color: Colors.black.withValues(alpha: .12)),
      ],
    );
  }
}

class _FallbackBackground extends StatelessWidget {
  const _FallbackBackground();

  @override
  Widget build(BuildContext context) {
    return const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF153D35), Color(0xFF061219), Color(0xFF2C1320)],
        ),
      ),
    );
  }
}

class _LandscapePlayerContent extends StatelessWidget {
  const _LandscapePlayerContent({
    required this.player,
    required this.auth,
    required this.song,
    required this.resolution,
    required this.editing,
    required this.onStartEdit,
    required this.onClose,
    required this.onQueue,
    required this.onArtistTap,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final QuickActionResolution resolution;
  final bool editing;
  final VoidCallback onStartEdit;
  final VoidCallback onClose;
  final VoidCallback onQueue;
  final ValueChanged<Song> onArtistTap;

  static const _maxWidth = 1180.0;

  static EdgeInsets _padding(bool compact) => compact
      ? const EdgeInsets.fromLTRB(14, 4, 16, 8)
      : const EdgeInsets.fromLTRB(24, 10, 30, 14);

  static double _columnGap(bool compact) => compact ? 18 : 32;

  static double controlWidth(Size available) {
    final compact = available.height < 350;
    final columnsWidth =
        math.min(available.width, _maxWidth) -
        _padding(compact).horizontal -
        _columnGap(compact);
    final proportionalWidth = columnsWidth * 12 / 21;
    // 为横屏手机的默认 3 项留出左右各两个槽位，左栏至少保留 244。
    const defaultShortcutWidth =
        playerCoreControlsWidth + 4 * playerControlTargetSize;
    final prioritizedWidth = math.min(columnsWidth - 244, defaultShortcutWidth);
    return math.max(0.0, math.max(proportionalWidth, prioritizedWidth));
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 350;
        return Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: _maxWidth),
            child: Padding(
              padding: _padding(compact),
              child: Column(
                children: [
                  _LandscapeHeader(
                    player: player,
                    auth: auth,
                    song: song,
                    excludeIds: resolution.excludeIds,
                    onStartEdit: onStartEdit,
                    editing: editing,
                    onClose: onClose,
                    compact: compact,
                    onArtistTap: onArtistTap,
                  ),
                  SizedBox(height: compact ? 2 : 10),
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: _LandscapeArtworkShowcase(
                            player: player,
                            song: song,
                            compact: compact,
                          ),
                        ),
                        SizedBox(width: _columnGap(compact)),
                        SizedBox(
                          width: controlWidth(constraints.biggest),
                          child: _LandscapeRightPanel(
                            player: player,
                            resolution: resolution,
                            editing: editing,
                            onQueue: onQueue,
                            compact: compact,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LandscapeHeader extends StatelessWidget {
  const _LandscapeHeader({
    required this.player,
    required this.auth,
    required this.song,
    required this.excludeIds,
    required this.onStartEdit,
    required this.editing,
    required this.onClose,
    required this.compact,
    required this.onArtistTap,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final Set<PlayerActionId> excludeIds;
  final VoidCallback onStartEdit;
  final bool editing;
  final VoidCallback onClose;
  final bool compact;
  final ValueChanged<Song> onArtistTap;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: auth,
      builder: (context, _) {
        final liked = auth.isLiked(song);
        return SizedBox(
          height: compact ? 40 : 48,
          child: Row(
            children: [
              _LandscapeHeaderButton(
                tooltip: '返回',
                size: compact ? 38 : 44,
                iconSize: compact ? 30 : 34,
                onPressed: onClose,
                icon: Icons.keyboard_arrow_left_rounded,
              ),
              SizedBox(width: compact ? 10 : 18),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      song.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: Colors.white.withValues(alpha: .92),
                        fontSize: compact ? 14 : 16,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                    if (!compact)
                      Text(
                        song.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Colors.white.withValues(alpha: .7),
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                  ],
                ),
              ),
              if (_canComment(song)) ...[
                _LandscapeHeaderButton(
                  tooltip: '评论',
                  size: compact ? 38 : 44,
                  iconSize: compact ? 20 : 22,
                  onPressed: editing
                      ? null
                      : () => _openComments(context, player, song),
                  icon: Icons.chat_bubble_outline_rounded,
                ),
                SizedBox(width: compact ? 6 : 8),
              ],
              _LandscapeHeaderButton(
                tooltip: liked ? '取消喜欢' : '喜欢',
                size: compact ? 38 : 44,
                iconSize: compact ? 22 : 24,
                onPressed: song.source == SongSource.kugou
                    ? () => auth.toggleLike(song)
                    : null,
                icon: liked
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
              ),
              SizedBox(width: compact ? 6 : 8),
              _LandscapeHeaderButton(
                tooltip: '更多',
                size: compact ? 38 : 44,
                iconSize: compact ? 22 : 24,
                onPressed: editing ? null : () => _showMoreSheet(context),
                icon: Icons.more_horiz_rounded,
              ),
            ],
          ),
        );
      },
    );
  }

  void _showMoreSheet(BuildContext context) {
    showSongActionSheet(
      context: context,
      song: song,
      isScrollControlled: MediaQuery.sizeOf(context).height < 300,
      actions: _playerMoreActions(
        context: context,
        song: song,
        player: player,
        auth: auth,
        excludeIds: excludeIds,
        onStartEdit: onStartEdit,
      ),
    );
  }
}

class _LandscapeHeaderButton extends StatelessWidget {
  const _LandscapeHeaderButton({
    required this.tooltip,
    required this.size,
    required this.iconSize,
    required this.onPressed,
    required this.icon,
  });

  final String tooltip;
  final double size;
  final double iconSize;
  final VoidCallback? onPressed;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: .12),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: SizedBox.square(
          dimension: size,
          child: IconButton(
            color: Colors.white,
            iconSize: iconSize,
            padding: EdgeInsets.zero,
            constraints: BoxConstraints.tightFor(width: size, height: size),
            onPressed: onPressed,
            icon: Icon(icon),
          ),
        ),
      ),
    );
  }
}

class _LandscapeArtworkShowcase extends StatefulWidget {
  const _LandscapeArtworkShowcase({
    required this.player,
    required this.song,
    required this.compact,
  });

  final PlayerController player;
  final Song song;
  final bool compact;

  @override
  State<_LandscapeArtworkShowcase> createState() =>
      _LandscapeArtworkShowcaseState();
}

class _LandscapeArtworkShowcaseState extends State<_LandscapeArtworkShowcase>
    with SingleTickerProviderStateMixin {
  late final AnimationController _rotationController;

  @override
  void initState() {
    super.initState();
    _rotationController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 32),
    );
    _syncRotation();
  }

  @override
  void didUpdateWidget(covariant _LandscapeArtworkShowcase oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.song.hash != widget.song.hash) {
      _rotationController.value = 0;
    }
    _syncRotation();
  }

  @override
  void dispose() {
    _rotationController.dispose();
    super.dispose();
  }

  void _syncRotation() {
    if (widget.player.isPlaying) {
      if (!_rotationController.isAnimating) {
        _rotationController.repeat();
      }
    } else if (_rotationController.isAnimating) {
      _rotationController.stop(canceled: false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final available = math.min(constraints.maxWidth, constraints.maxHeight);
        final maxDisc = AdaptiveLayout.isTablet(context) ? 470.0 : 330.0;
        final discSize = (available * (widget.compact ? .84 : .9))
            .clamp(150.0, maxDisc)
            .toDouble();
        final coverSize = discSize * (widget.compact ? .58 : .70);

        return Center(
          child: SizedBox.square(
            dimension: discSize,
            child: AnimatedBuilder(
              animation: _rotationController,
              builder: (context, child) {
                return Transform.rotate(
                  angle: _rotationController.value * math.pi * 2,
                  child: child,
                );
              },
              child: Stack(
                alignment: Alignment.center,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: RadialGradient(
                        colors: [
                          Colors.white.withValues(alpha: .88),
                          Colors.white.withValues(alpha: .58),
                          Colors.white.withValues(alpha: .22),
                        ],
                        stops: const [0, .62, 1],
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: .26),
                          blurRadius: 30,
                          offset: const Offset(0, 18),
                        ),
                      ],
                    ),
                    child: const SizedBox.expand(),
                  ),
                  for (final ratio in const [.36, .52, .68, .82])
                    SizedBox.square(
                      dimension: discSize * ratio,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: Colors.white.withValues(alpha: .16),
                          ),
                        ),
                      ),
                    ),
                  ClipOval(
                    child: Artwork(
                      url: widget.song.coverUrl,
                      size: coverSize,
                      borderRadius: coverSize,
                    ),
                  ),
                  SizedBox.square(
                    dimension: discSize * .08,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: Colors.white.withValues(alpha: .82),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LandscapeRightPanel extends StatelessWidget {
  const _LandscapeRightPanel({
    required this.player,
    required this.resolution,
    required this.editing,
    required this.onQueue,
    required this.compact,
  });

  final PlayerController player;
  final QuickActionResolution resolution;
  final bool editing;
  final VoidCallback onQueue;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final veryTight = constraints.maxHeight < 220;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: _LyricViewport(
                player: player,
                songHash: player.currentSong?.hash ?? '',
                lyrics: player.lyrics,
                activeIndex: player.activeLyricIndex,
                seekRevision: player.seekRevision,
                displayMode: player.lyricDisplayMode,
                landscape: true,
                compact: compact || veryTight,
              ),
            ),
            // 在歌词视口和进度区之间保留短间距。
            SizedBox(height: veryTight ? 8 : (compact ? 10 : 14)),
            _Progress(player: player, bright: true, compact: true),
            SizedBox(height: veryTight ? 0 : 4),
            _Controls(
              player: player,
              bright: true,
              landscape: true,
              onQueue: onQueue,
              resolution: resolution,
              editing: editing,
            ),
          ],
        );
      },
    );
  }
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.player,
    required this.auth,
    required this.song,
    required this.onClose,
    required this.onArtistTap,
    required this.excludeIds,
    required this.onStartEdit,
    required this.editing,
  });

  final PlayerController player;
  final AuthController auth;
  final Song song;
  final VoidCallback onClose;
  final ValueChanged<Song> onArtistTap;
  final Set<PlayerActionId> excludeIds;
  final VoidCallback onStartEdit;
  final bool editing;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: auth,
      builder: (context, _) {
        final liked = auth.isLiked(song);
        return Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 16, 6),
          child: Row(
            children: [
              IconButton(
                tooltip: '返回',
                color: Colors.white,
                onPressed: onClose,
                icon: const Icon(Icons.keyboard_arrow_down_rounded),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      song.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        color: Colors.white,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      song.artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Colors.white.withValues(alpha: .82),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
              _GlassIconButton(
                tooltip: liked ? '取消喜欢' : '喜欢',
                onPressed: song.source == SongSource.kugou
                    ? () => auth.toggleLike(song)
                    : null,
                icon: liked
                    ? Icons.favorite_rounded
                    : Icons.favorite_border_rounded,
              ),
              const SizedBox(width: 8),
              _GlassIconButton(
                tooltip: '更多',
                onPressed: editing ? null : () => _showMoreSheet(context),
                icon: Icons.more_horiz_rounded,
              ),
            ],
          ),
        );
      },
    );
  }

  void _showMoreSheet(BuildContext context) {
    showSongActionSheet(
      context: context,
      song: song,
      actions: _playerMoreActions(
        context: context,
        song: song,
        player: player,
        auth: auth,
        excludeIds: excludeIds,
        onStartEdit: onStartEdit,
        isGrid: true,
      ),
    );
  }
}

class _PosterPlayerPage extends StatefulWidget {
  final VoidCallback onLyrics;
  final List<PlayerAction> actions;
  const _PosterPlayerPage({
    required this.onLyrics,
    required this.actions,
    super.key,
    required this.player,
    required this.song,
    required this.resolution,
    required this.editing,
    required this.onQueue,
  });

  final PlayerController player;
  final Song song;
  final QuickActionResolution resolution;
  final bool editing;
  final VoidCallback onQueue;

  @override
  State<_PosterPlayerPage> createState() => _PosterPlayerPageState();
}

class _PosterPlayerPageState extends State<_PosterPlayerPage>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxHeight < 620;
        final artworkMaxWidth = math.min(
          compact ? 250.0 : 330.0,
          math.max(0.0, constraints.maxHeight - (compact ? 340 : 360)),
        );

        return Padding(
          padding: const EdgeInsets.fromLTRB(28, 12, 28, 18),
          child: Column(
            children: [
              const Spacer(),
              Semantics(
                button: true,
                label: '查看歌词',
                child: GestureDetector(
                  onTap: widget.onLyrics,
                  behavior: HitTestBehavior.opaque,
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: artworkMaxWidth),
                    child: AspectRatio(
                      aspectRatio: 1,
                      child: Artwork(
                        url: widget.song.coverUrl,
                        size: double.infinity,
                        borderRadius: 8,
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(height: compact ? 10 : 20),
              Semantics(
                button: true,
                label: '展开歌词',
                child: GestureDetector(
                  onTap: widget.onLyrics,
                  behavior: HitTestBehavior.opaque,
                  child: _PosterLyricPreview(player: widget.player),
                ),
              ),
              _SongActionsRow(
                player: widget.player,
                song: widget.song,
                actions: widget.actions,
                editing: widget.editing,
              ),
              const Spacer(),
              _Progress(player: widget.player, bright: true),
              const SizedBox(height: 10),
              _Controls(
                player: widget.player,
                bright: true,
                resolution: widget.resolution,
                editing: widget.editing,
                onQueue: widget.onQueue,
              ),
            ],
          ),
        );
      },
    );
  }
}

int _activeLyricIndexFor(List<LyricLine> lyrics, Duration position) {
  if (lyrics.isEmpty) {
    return -1;
  }
  var low = 0;
  var high = lyrics.length - 1;
  var result = 0;
  while (low <= high) {
    final middle = (low + high) >> 1;
    if (position >= lyrics[middle].time) {
      result = middle;
      low = middle + 1;
    } else {
      high = middle - 1;
    }
  }
  return result;
}

class _LyricScrollCurve extends Curve {
  const _LyricScrollCurve();

  @override
  double transformInternal(double t) {
    final eased = 1 - math.pow(1 - t, 3.2);
    final tension = math.sin(t * math.pi) * .035 * (1 - t);
    return (eased + tension).clamp(0.0, 1.0).toDouble();
  }
}

class _LyricLineTensionCurve extends Curve {
  const _LyricLineTensionCurve();

  @override
  double transformInternal(double t) {
    final eased = 1 - math.pow(1 - t, 4);
    final settle = math.sin(t * math.pi) * .05 * (1 - t);
    return (eased + settle).clamp(0.0, 1.0).toDouble();
  }
}

class _PosterLyricPreview extends StatefulWidget {
  const _PosterLyricPreview({required this.player});

  final PlayerController player;

  @override
  State<_PosterLyricPreview> createState() => _PosterLyricPreviewState();
}

class _PosterLyricPreviewState extends State<_PosterLyricPreview>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _position = Duration.zero;

  @override
  void initState() {
    super.initState();
    _position = widget.player.smoothPosition;
    widget.player.positionListenable.addListener(_handlePositionChanged);
    _ticker = createTicker(_onTick);
    _syncTicker();
  }

  @override
  void didUpdateWidget(covariant _PosterLyricPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.positionListenable.removeListener(
        _handlePositionChanged,
      );
      widget.player.positionListenable.addListener(_handlePositionChanged);
    }
    _position = widget.player.smoothPosition;
    _syncTicker();
  }

  void _handlePositionChanged() {
    if (!mounted || !widget.player.isScrubbing) return;
    setState(() => _position = widget.player.positionListenable.value);
  }

  @override
  void dispose() {
    widget.player.positionListenable.removeListener(_handlePositionChanged);
    _ticker.dispose();
    super.dispose();
  }

  void _syncTicker() {
    final shouldTick =
        widget.player.isPlaying &&
        widget.player.lyrics.isNotEmpty &&
        !widget.player.isScrubbing;
    if (shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.player.isScrubbing) {
      return;
    }
    setState(() => _position = widget.player.smoothPosition);
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = widget.player.lyrics;
    if (lyrics.isEmpty) {
      return SizedBox(
        height: 104,
        child: Center(
          child: Text(
            widget.player.isPreparing ? '歌词加载中...' : '暂无歌词',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: Colors.white.withValues(alpha: .78),
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      );
    }

    final index = _activeLyricIndexFor(lyrics, _position);
    final current = lyrics[index];
    final next = index + 1 < lyrics.length ? lyrics[index + 1] : null;
    final currentStyle = Theme.of(context).textTheme.titleLarge!.copyWith(
      color: Colors.white,
      fontSize: 22,
      height: 1.22,
      fontWeight: FontWeight.w900,
    );
    final nextStyle = Theme.of(context).textTheme.titleMedium!.copyWith(
      color: Colors.white.withValues(alpha: .46),
      height: 1.18,
      fontWeight: FontWeight.w700,
    );

    return SizedBox(
      height: 96,
      child: AnimatedSwitcher(
        duration: const Duration(milliseconds: 260),
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeOutCubic,
        child: Column(
          key: ValueKey(current.time.inMilliseconds),
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              height: 36,
              child: _MarqueeSingleLine(
                textKey: current.time.inMilliseconds,
                child: _LyricText(
                  line: current,
                  active: true,
                  position: _position,
                  styleOverride: currentStyle,
                  textAlign: TextAlign.center,
                  singleLine: true,
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              height: 25,
              child: _MarqueeSingleLine(
                textKey: next?.time.inMilliseconds ?? -1,
                child: Text(
                  next?.text ?? '',
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.visible,
                  style: nextStyle,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MarqueeSingleLine extends StatefulWidget {
  const _MarqueeSingleLine({required this.child, required this.textKey});

  final Widget child;
  final Object textKey;

  @override
  State<_MarqueeSingleLine> createState() => _MarqueeSingleLineState();
}

class _MarqueeSingleLineState extends State<_MarqueeSingleLine>
    with SingleTickerProviderStateMixin {
  final _viewportKey = GlobalKey();
  final _contentKey = GlobalKey();
  late final AnimationController _controller;
  double _overflow = 0;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
  }

  @override
  void didUpdateWidget(covariant _MarqueeSingleLine oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.textKey != widget.textKey) {
      _controller
        ..stop()
        ..reset();
      _overflow = 0;
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _measure());
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _measure() {
    if (!mounted) {
      return;
    }
    final viewport = _viewportKey.currentContext?.size?.width ?? 0;
    final content = _contentKey.currentContext?.size?.width ?? 0;
    final overflow = math.max(0.0, content - viewport);
    if ((overflow - _overflow).abs() < 1) {
      return;
    }
    setState(() => _overflow = overflow);
    if (overflow > 0) {
      _controller
        ..duration = Duration(milliseconds: (overflow * 42).round() + 2600)
        ..repeat(reverse: true);
    } else {
      _controller
        ..stop()
        ..reset();
    }
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return ClipRect(
          key: _viewportKey,
          child: SizedBox(
            width: constraints.maxWidth,
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, child) {
                final offset = _overflow <= 0
                    ? 0.0
                    : -_overflow * _controller.value;
                return Align(
                  alignment: _overflow <= 0
                      ? Alignment.center
                      : Alignment.centerLeft,
                  child: Transform.translate(
                    offset: Offset(offset, 0),
                    child: child,
                  ),
                );
              },
              child: OverflowBox(
                minWidth: 0,
                maxWidth: double.infinity,
                alignment: Alignment.centerLeft,
                child: RepaintBoundary(key: _contentKey, child: widget.child),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _LyricPlayerPage extends StatefulWidget {
  const _LyricPlayerPage({
    super.key,
    required this.player,
    required this.song,
    required this.focusRequest,
    required this.isPageActive,
    required this.isPageVisible,
    required this.isPageTransitioning,
  });

  final PlayerController player;
  final Song song;
  final int focusRequest;
  final bool isPageActive;
  final bool isPageVisible;
  final bool isPageTransitioning;

  @override
  State<_LyricPlayerPage> createState() => _LyricPlayerPageState();
}

class _LyricPlayerPageState extends State<_LyricPlayerPage>
    with AutomaticKeepAliveClientMixin {
  late LyricDisplayMode _displayMode;

  /// 歌词字体缩放倍率（持久化）。
  static const _lyricScaleKey = 'settings.lyric_scale';
  double _lyricScale = 1.0;

  @override
  void initState() {
    super.initState();
    _displayMode = widget.player.lyricDisplayMode;
    _loadLyricScale();
  }

  Future<void> _loadLyricScale() async {
    final prefs = await SharedPreferences.getInstance();
    if (mounted) {
      setState(() => _lyricScale = prefs.getDouble(_lyricScaleKey) ?? 1.0);
    }
  }

  Future<void> _setLyricScale(double scale) async {
    final clamped = scale.clamp(0.7, 1.6);
    setState(() => _lyricScale = clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_lyricScaleKey, clamped);
  }

  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant _LyricPlayerPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.song.hash != widget.song.hash ||
        oldWidget.player.lyrics != widget.player.lyrics ||
        oldWidget.player.lyricDisplayMode != widget.player.lyricDisplayMode) {
      // 使用控制器中的持久化偏好，避免首轮歌词异步载入时回退到仅原文。
      _displayMode = _normalizeLyricDisplayMode(
        widget.player.lyrics,
        widget.player.lyricDisplayMode,
      );
    }
  }

  LyricDisplayMode _normalizeLyricDisplayMode(
    List<LyricLine> lyrics,
    LyricDisplayMode currentMode,
  ) {
    final availableModes = _availableLyricDisplayModes(lyrics);
    if (availableModes.contains(currentMode)) {
      return currentMode;
    }
    return availableModes.isNotEmpty
        ? availableModes.first
        : _LyricDisplayMode.lyricsOnly;
  }

  void _toggleLyricDisplayMode() {
    final availableModes = _availableLyricDisplayModes(widget.player.lyrics);
    if (availableModes.length <= 1) {
      return;
    }

    final currentIndex = availableModes.indexOf(_displayMode);
    final nextIndex = currentIndex >= 0
        ? (currentIndex + 1) % availableModes.length
        : 0;
    final nextMode = availableModes[nextIndex];
    setState(() => _displayMode = nextMode);
    widget.player.setLyricDisplayMode(nextMode);
  }

  Future<void> _showLyricSettings() async {
    final pick = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: const Color(0xff202124),
      showDragHandle: true,
      useSafeArea: true,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, refresh) {
          return SafeArea(
            top: false,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(22, 0, 22, 18),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Text(
                    '歌词设置',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Row(
                    children: [
                      const Text(
                        '歌词字号',
                        style: TextStyle(color: Colors.white, fontSize: 16),
                      ),
                      const Spacer(),
                      Text(
                        '${(_lyricScale * 100).round()}%',
                        style: const TextStyle(color: Colors.white70),
                      ),
                    ],
                  ),
                  Row(
                    children: [
                      const Icon(
                        Icons.text_decrease_rounded,
                        color: Colors.white70,
                        size: 18,
                      ),
                      Expanded(
                        child: Slider(
                          activeColor: Colors.white,
                          inactiveColor: Colors.white24,
                          min: 0.7,
                          max: 1.6,
                          divisions: 9,
                          value: _lyricScale,
                          onChanged: (value) {
                            if (!mounted) return;
                            _setLyricScale(value);
                            refresh(() {});
                          },
                        ),
                      ),
                      const Icon(
                        Icons.text_increase_rounded,
                        color: Colors.white70,
                      ),
                    ],
                  ),
                  const Divider(color: Colors.white12),
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(
                      Icons.manage_search_rounded,
                      color: Colors.white,
                    ),
                    title: const Text(
                      '更换歌词',
                      style: TextStyle(color: Colors.white),
                    ),
                    trailing: const Icon(
                      Icons.chevron_right_rounded,
                      color: Colors.white54,
                    ),
                    onTap: () => Navigator.pop(sheetContext, true),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (pick == true && mounted) {
      await showLyricCandidatePicker(
        context: context,
        player: widget.player,
        song: widget.song,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final availableModes = _availableLyricDisplayModes(widget.player.lyrics);
    final canToggleLyricDisplayMode = availableModes.length > 1;
    // 控制器是唯一的显示模式来源，保证切歌后首轮歌词也带翻译。
    final displayMode = _normalizeLyricDisplayMode(
      widget.player.lyrics,
      widget.player.lyricDisplayMode,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 10),
      child: Column(
        children: [
          Expanded(
            child: _LyricViewport(
              player: widget.player,
              songHash: widget.song.hash,
              lyrics: widget.player.lyrics,
              activeIndex: widget.player.activeLyricIndex,
              seekRevision: widget.player.seekRevision,
              displayMode: displayMode,
              focusRequest: widget.focusRequest,
              isPageActive: widget.isPageActive,
              isPageVisible: widget.isPageVisible,
              isPageTransitioning: widget.isPageTransitioning,
              lyricScale: _lyricScale,
            ),
          ),
          Row(
            children: [
              const Spacer(),
              _GlassIconButton(
                tooltip: '歌词设置',
                onPressed: _showLyricSettings,
                icon: Icons.text_fields_rounded,
              ),
              if (canToggleLyricDisplayMode) ...[
                const SizedBox(width: 8),
                _GlassIconButton(
                  tooltip: '切换歌词模式（当前：${_lyricDisplayModeLabel(displayMode)}）',
                  onPressed: _toggleLyricDisplayMode,
                  icon: switch (displayMode) {
                    _LyricDisplayMode.lyricsWithTranslation =>
                      Icons.translate_rounded,
                    _LyricDisplayMode.lyricsWithRomanization =>
                      Icons.record_voice_over_rounded,
                    _LyricDisplayMode.lyricsOnly => Icons.lyrics_rounded,
                  },
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// 搜索并打开歌词候选选择页（竖屏歌词页按钮与横屏"更多"面板共用入口）。
Future<void> showLyricCandidatePicker({
  required BuildContext context,
  required PlayerController player,
  required Song song,
}) async {
  List<LyricCandidate> candidates;
  try {
    candidates = await player.searchLyricCandidates(song);
  } catch (_) {
    Toast.error('歌词搜索失败');
    return;
  }
  if (candidates.isEmpty) {
    Toast.info('没有找到可用歌词');
    return;
  }
  if (!context.mounted) return;
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => _LyricCandidatePreviewPage(
        player: player,
        song: song,
        candidates: candidates,
      ),
    ),
  );
}

class _LyricCandidatePreviewPage extends StatefulWidget {
  const _LyricCandidatePreviewPage({
    required this.player,
    required this.song,
    required this.candidates,
  });

  final PlayerController player;
  final Song song;
  final List<LyricCandidate> candidates;

  @override
  State<_LyricCandidatePreviewPage> createState() =>
      _LyricCandidatePreviewPageState();
}

class _LyricCandidatePreviewPageState
    extends State<_LyricCandidatePreviewPage> {
  late final PageController _pageController;
  final Map<int, Future<List<LyricLine>>> _previews = {};
  int _pageIndex = 0;
  bool _applying = false;

  @override
  void initState() {
    super.initState();
    final selected = widget.player.manualLyricCandidateFor(widget.song);
    final initialIndex = selected == null
        ? 0
        : widget.candidates.indexWhere(
            (candidate) =>
                candidate.id == selected.id &&
                candidate.accessKey == selected.accessKey,
          );
    _pageIndex = initialIndex < 0 ? 0 : initialIndex;
    _pageController = PageController(initialPage: _pageIndex);
    _previewFor(_pageIndex);
    _preloadAdjacent(_pageIndex);
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  Future<List<LyricLine>> _previewFor(int index) {
    return _previews.putIfAbsent(
      index,
      () => widget.player.previewLyricCandidate(widget.candidates[index]),
    );
  }

  void _preloadAdjacent(int index) {
    for (final adjacent in [index - 1, index + 1]) {
      if (adjacent >= 0 && adjacent < widget.candidates.length) {
        _previewFor(adjacent);
      }
    }
  }

  Future<void> _applyCurrent() async {
    if (_applying) return;
    setState(() => _applying = true);
    try {
      final preview = await _previewFor(_pageIndex);
      final ok = await widget.player.selectLyricCandidate(
        widget.song,
        widget.candidates[_pageIndex],
        preview: preview,
      );
      if (!mounted) return;
      if (ok) {
        Navigator.of(context).pop();
      } else {
        Toast.error('歌词加载失败');
      }
    } catch (_) {
      if (mounted) Toast.error('歌词加载失败');
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  Future<void> _restoreAutomatic() async {
    if (_applying) return;
    setState(() => _applying = true);
    try {
      await widget.player.restoreAutomaticLyrics(widget.song);
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (mounted) Toast.error('恢复智能推荐失败');
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final candidate = widget.candidates[_pageIndex];
    final title = candidate.title?.trim().isNotEmpty == true
        ? candidate.title!.trim()
        : widget.song.title;
    final artist = candidate.artist?.trim().isNotEmpty == true
        ? candidate.artist!.trim()
        : widget.song.artist;

    return Scaffold(
      backgroundColor: const Color(0xFF181A14),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        foregroundColor: Colors.white,
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
            ),
            Text(
              '$artist · ${_pageIndex + 1}/${widget.candidates.length}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: Colors.white.withValues(alpha: .62),
                fontSize: 12,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: '恢复智能推荐',
            onPressed: _applying ? null : _restoreAutomatic,
            icon: const Icon(Icons.auto_awesome_rounded),
          ),
        ],
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: Opacity(
              opacity: .16,
              child: _ArtworkBackground(
                song: widget.song,
                player: widget.player,
              ),
            ),
          ),
          Positioned.fill(
            child: ColoredBox(color: Colors.black.withValues(alpha: .42)),
          ),
          Column(
            children: [
              Expanded(
                child: PageView.builder(
                  controller: _pageController,
                  itemCount: widget.candidates.length,
                  onPageChanged: (index) {
                    setState(() => _pageIndex = index);
                    _preloadAdjacent(index);
                  },
                  itemBuilder: (context, index) =>
                      FutureBuilder<List<LyricLine>>(
                        future: _previewFor(index),
                        builder: (context, snapshot) {
                          if (snapshot.connectionState !=
                              ConnectionState.done) {
                            return const Center(
                              child: CircularProgressIndicator(
                                strokeWidth: 2.5,
                              ),
                            );
                          }
                          if (snapshot.hasError) {
                            return _LyricPreviewError(
                              onRetry: () {
                                setState(() {
                                  _previews.remove(index);
                                  _previewFor(index);
                                });
                              },
                            );
                          }
                          final lines = snapshot.data ?? const <LyricLine>[];
                          if (lines.isEmpty) {
                            return const Center(
                              child: Text(
                                '这份歌词没有可预览内容',
                                style: TextStyle(color: Colors.white70),
                              ),
                            );
                          }
                          return _CandidateLyricPreview(
                            player: widget.player,
                            lines: lines,
                          );
                        },
                      ),
                ),
              ),
              SafeArea(
                top: false,
                minimum: const EdgeInsets.fromLTRB(20, 8, 20, 16),
                child: Row(
                  children: [
                    Icon(
                      Icons.swipe_rounded,
                      size: 20,
                      color: Colors.white.withValues(alpha: .58),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '左右滑动切换歌词',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: Colors.white.withValues(alpha: .58),
                      ),
                    ),
                    const Spacer(),
                    FilledButton.icon(
                      onPressed: _applying ? null : _applyCurrent,
                      icon: _applying
                          ? const SizedBox.square(
                              dimension: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.check_rounded),
                      label: const Text('使用此歌词'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _CandidateLyricPreview extends StatefulWidget {
  const _CandidateLyricPreview({required this.player, required this.lines});

  final PlayerController player;
  final List<LyricLine> lines;

  @override
  State<_CandidateLyricPreview> createState() => _CandidateLyricPreviewState();
}

class _CandidateLyricPreviewState extends State<_CandidateLyricPreview> {
  static const _lineExtent = 92.0;

  final _controller = ScrollController();
  int _activeIndex = -1;
  bool _positioned = false;

  @override
  void initState() {
    super.initState();
    _activeIndex = _activeIndexFor(widget.player.smoothPosition);
    widget.player.positionListenable.addListener(_handlePositionChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncToActive());
  }

  @override
  void didUpdateWidget(covariant _CandidateLyricPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.positionListenable.removeListener(
        _handlePositionChanged,
      );
      widget.player.positionListenable.addListener(_handlePositionChanged);
    }
    if (oldWidget.lines != widget.lines) {
      _positioned = false;
      _activeIndex = _activeIndexFor(widget.player.smoothPosition);
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncToActive());
    }
  }

  @override
  void dispose() {
    widget.player.positionListenable.removeListener(_handlePositionChanged);
    _controller.dispose();
    super.dispose();
  }

  int _activeIndexFor(Duration position) {
    var low = 0;
    var high = widget.lines.length - 1;
    var result = 0;
    while (low <= high) {
      final middle = (low + high) >> 1;
      if (position >= widget.lines[middle].time) {
        result = middle;
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return result;
  }

  void _handlePositionChanged() {
    if (!mounted) return;
    final next = _activeIndexFor(widget.player.smoothPosition);
    if (next == _activeIndex) return;
    setState(() => _activeIndex = next);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _syncToActive(animated: true);
    });
  }

  void _syncToActive({bool animated = false}) {
    if (!mounted || !_controller.hasClients || _activeIndex < 0) return;
    final offset = lyricPreviewScrollOffset(
      activeIndex: _activeIndex,
      lineExtent: _lineExtent,
      topPadding: 44,
      viewportHeight: _controller.position.viewportDimension,
      maxScrollExtent: _controller.position.maxScrollExtent,
    );
    if ((_controller.offset - offset).abs() < 1) return;
    if (!_positioned || !animated) {
      _positioned = true;
      _controller.jumpTo(offset);
      return;
    }
    _controller.animateTo(
      offset,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Duration>(
      valueListenable: widget.player.positionListenable,
      builder: (context, _, _) {
        return ListView.builder(
          controller: _controller,
          itemExtent: _lineExtent,
          padding: const EdgeInsets.fromLTRB(28, 44, 28, 96),
          itemCount: widget.lines.length,
          itemBuilder: (context, index) {
            final line = widget.lines[index];
            final isActive = index == _activeIndex;
            return AnimatedOpacity(
              duration: const Duration(milliseconds: 180),
              opacity: isActive ? 1 : .52,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Text(
                      line.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: isActive ? 22 : 18,
                        height: 1.25,
                        fontWeight: isActive
                            ? FontWeight.w800
                            : FontWeight.w500,
                      ),
                    ),
                    if (line.translation?.trim().isNotEmpty == true) ...[
                      const SizedBox(height: 5),
                      Text(
                        line.translation!.trim(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: .78),
                          fontSize: isActive ? 15 : 13,
                          height: 1.25,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

@visibleForTesting
double lyricPreviewScrollOffset({
  required int activeIndex,
  required double lineExtent,
  required double topPadding,
  required double viewportHeight,
  required double maxScrollExtent,
}) {
  if (activeIndex < 0) return 0;
  return (topPadding + activeIndex * lineExtent - viewportHeight * .34)
      .clamp(0.0, maxScrollExtent)
      .toDouble();
}

class _LyricPreviewError extends StatelessWidget {
  const _LyricPreviewError({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.error_outline_rounded, color: Colors.white70),
          const SizedBox(height: 12),
          const Text('歌词预览加载失败', style: TextStyle(color: Colors.white70)),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: onRetry,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}

class _LyricViewport extends StatefulWidget {
  const _LyricViewport({
    required this.player,
    required this.songHash,
    required this.lyrics,
    required this.activeIndex,
    required this.seekRevision,
    required this.displayMode,
    this.focusRequest = 0,
    this.isPageActive = true,
    this.isPageVisible = true,
    this.isPageTransitioning = false,
    this.lyricScale = 1,
    this.landscape = false,
    this.compact = false,
  });

  final PlayerController player;
  final String songHash;
  final List<LyricLine> lyrics;
  final int activeIndex;
  final int seekRevision;
  final LyricDisplayMode displayMode;
  final int focusRequest;
  final bool isPageActive;
  final bool isPageVisible;
  final bool isPageTransitioning;
  final double lyricScale;
  final bool landscape;
  final bool compact;

  @override
  State<_LyricViewport> createState() => _LyricViewportState();
}

class _LyricViewportState extends State<_LyricViewport>
    with TickerProviderStateMixin {
  final _controller = ScrollController();
  final _landscapePrimaryKey = GlobalKey();
  Size? _landscapeSize;
  TextScaler? _landscapeTextScaler;
  late final Ticker _ticker;
  late final AnimationController _lineMotionController;
  var _lineKeys = <GlobalKey>[];
  Timer? _resumeAutoScrollTimer;
  Duration _framePosition = Duration.zero;
  late final ValueNotifier<Duration> _framePositionNotifier;
  int _frameActiveIndex = -1;
  int _landscapeLayoutIndex = -1;
  int _motionFromIndex = -1;
  int _motionToIndex = -1;
  bool _manualScrolling = false;
  bool _alignmentRetryScheduled = false;
  double _scrollStretch = 0;

  @override
  void initState() {
    super.initState();
    _syncLineKeys();
    _framePosition = widget.player.smoothPosition;
    _framePositionNotifier = ValueNotifier(_framePosition);
    widget.player.positionListenable.addListener(_handlePositionChanged);
    _frameActiveIndex = _activeIndexFor(_framePosition);
    _landscapeLayoutIndex = _frameActiveIndex;
    _motionFromIndex = _frameActiveIndex;
    _motionToIndex = _frameActiveIndex;
    _lineMotionController =
        AnimationController(
            vsync: this,
            duration: const Duration(milliseconds: 520),
          )
          ..value = 1
          ..addListener(_handleLineMotionTick);
    _ticker = createTicker(_onTick);
    _syncTicker();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _syncToActive(immediate: true, resetManualScroll: false),
    );
  }

  @override
  void didUpdateWidget(covariant _LyricViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.player != widget.player) {
      oldWidget.player.positionListenable.removeListener(
        _handlePositionChanged,
      );
      widget.player.positionListenable.addListener(_handlePositionChanged);
    }
    final songChanged = oldWidget.songHash != widget.songHash;
    final lyricsChanged = oldWidget.lyrics != widget.lyrics;
    _syncLineKeys(force: songChanged || lyricsChanged);
    _framePosition = widget.player.smoothPosition;
    final nextIndex = _activeIndexFor(_framePosition);
    final focusRequested = oldWidget.focusRequest != widget.focusRequest;
    final seekChanged = oldWidget.seekRevision != widget.seekRevision;
    final landscapeLayoutChanged =
        widget.landscape &&
        (oldWidget.displayMode != widget.displayMode ||
            oldWidget.compact != widget.compact);
    final activeIndexChanged = oldWidget.activeIndex != widget.activeIndex;
    final becameActive = !oldWidget.isPageActive && widget.isPageActive;
    final transitionFinished =
        oldWidget.isPageTransitioning && !widget.isPageTransitioning;
    if (songChanged ||
        lyricsChanged ||
        focusRequested ||
        seekChanged ||
        landscapeLayoutChanged ||
        activeIndexChanged ||
        becameActive ||
        transitionFinished) {
      final shouldResetManualScroll =
          songChanged ||
          lyricsChanged ||
          focusRequested ||
          seekChanged ||
          widget.player.isScrubbing;
      final immediateAlign =
          songChanged ||
          lyricsChanged ||
          focusRequested ||
          seekChanged ||
          landscapeLayoutChanged ||
          widget.player.isScrubbing;
      _setFrameState(
        position: _framePosition,
        activeIndex: nextIndex,
        animateMotion: !immediateAlign,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _syncToActive(
          immediate: immediateAlign,
          resetManualScroll: shouldResetManualScroll,
        );
      });
    }
    _syncTicker();
  }

  @override
  void dispose() {
    widget.player.positionListenable.removeListener(_handlePositionChanged);
    _resumeAutoScrollTimer?.cancel();
    _lineMotionController
      ..removeListener(_handleLineMotionTick)
      ..dispose();
    _ticker.dispose();
    _framePositionNotifier.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _handlePositionChanged() {
    if (!mounted || (!widget.landscape && !widget.player.isScrubbing)) return;
    final isScrubbing = widget.player.isScrubbing;
    final position = widget.player.positionListenable.value;
    final activeIndex = _activeIndexFor(position);
    final activeChanged = activeIndex != _frameActiveIndex;
    _setFrameState(
      position: position,
      activeIndex: activeIndex,
      animateMotion: false,
    );
    if (activeChanged) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _syncToActive(
          immediate: isScrubbing,
          resetManualScroll: isScrubbing,
        ),
      );
    }
  }

  void _handleLineMotionTick() {
    if (mounted) {
      setState(() {});
    }
  }

  void _syncLineKeys({bool force = false}) {
    if (!force && _lineKeys.length == widget.lyrics.length) {
      return;
    }
    _lineKeys = List.generate(widget.lyrics.length, (_) => GlobalKey());
  }

  void _syncTicker() {
    final shouldTick =
        widget.isPageVisible &&
        widget.player.isPlaying &&
        widget.lyrics.isNotEmpty &&
        !widget.player.isScrubbing;
    if (shouldTick && !_ticker.isActive) {
      _ticker.start();
    } else if (!shouldTick && _ticker.isActive) {
      _ticker.stop();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.player.isScrubbing) {
      return;
    }
    final position = widget.player.smoothPosition;
    final activeIndex = _activeIndexFor(position);
    final shouldScroll = activeIndex != _frameActiveIndex;
    _setFrameState(
      position: position,
      activeIndex: activeIndex,
      animateMotion: shouldScroll,
    );
    if (shouldScroll) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _alignToActive(animated: true),
      );
    }
  }

  int _activeIndexFor(Duration position) {
    return _activeLyricIndexFor(widget.lyrics, position);
  }

  bool get _canAlignToActive {
    return widget.isPageVisible &&
        !_manualScrolling &&
        _controller.hasClients &&
        _frameActiveIndex >= 0;
  }

  void _setFrameState({
    required Duration position,
    required int activeIndex,
    required bool animateMotion,
  }) {
    final activeChanged = _frameActiveIndex != activeIndex;
    if (activeChanged && !widget.landscape) {
      if (animateMotion) {
        _startLineMotion(_frameActiveIndex, activeIndex);
      } else {
        _finishLineMotion(activeIndex);
      }
    }
    _framePosition = position;
    _framePositionNotifier.value = position;
    final updateLandscapeLayout =
        widget.landscape &&
        !_manualScrolling &&
        _landscapeLayoutIndex != activeIndex;
    if (activeChanged || updateLandscapeLayout) {
      setState(() {
        _frameActiveIndex = activeIndex;
        if (updateLandscapeLayout) _landscapeLayoutIndex = activeIndex;
      });
    }
  }

  void _startLineMotion(int fromIndex, int toIndex) {
    if (fromIndex < 0 || toIndex < 0 || fromIndex == toIndex) {
      _finishLineMotion(toIndex);
      return;
    }
    _motionFromIndex = fromIndex;
    _motionToIndex = toIndex;
    _lineMotionController.forward(from: 0);
  }

  void _finishLineMotion(int index) {
    _motionFromIndex = index;
    _motionToIndex = index;
    _lineMotionController
      ..stop()
      ..value = 1;
  }

  void _alignToActive({required bool animated}) {
    if (!_canAlignToActive) {
      return;
    }
    if (_frameActiveIndex >= _lineKeys.length) {
      return;
    }
    final targetOffset = _targetOffsetForActive();
    if (targetOffset == null) {
      _scheduleAlignmentRetry(animated: animated);
      return;
    }

    if ((_controller.offset - targetOffset).abs() < .5 &&
        !_controller.position.isScrollingNotifier.value) {
      return;
    }

    if (animated && widget.isPageActive) {
      _controller.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 520),
        curve: const _LyricScrollCurve(),
      );
    } else {
      _controller.jumpTo(targetOffset);
    }
  }

  double? _targetOffsetForActive() {
    final context = _lineKeys[_frameActiveIndex].currentContext;
    final renderObject = context?.findRenderObject();
    if (renderObject == null) {
      return null;
    }
    final viewport = RenderAbstractViewport.maybeOf(renderObject);
    if (viewport == null) {
      return null;
    }
    final maxScroll = _controller.position.maxScrollExtent;
    if (widget.landscape) {
      final primary = _landscapePrimaryKey.currentContext?.findRenderObject();
      final size = _landscapeSize;
      if (primary is! RenderBox || renderObject is! RenderBox || size == null) {
        return null;
      }
      final usableHeight = _controller.position.viewportDimension;
      final centeredTop = (size.height - primary.size.height) / 2;
      final top = centeredTop.clamp(
        0.0,
        math.max(0.0, usableHeight - renderObject.size.height),
      );
      return (viewport.getOffsetToReveal(primary, 0).offset - top).clamp(
        0.0,
        maxScroll,
      );
    }
    return viewport
        .getOffsetToReveal(renderObject, .34)
        .offset
        .clamp(0.0, maxScroll)
        .toDouble();
  }

  void _scheduleAlignmentRetry({required bool animated}) {
    if (_alignmentRetryScheduled) {
      return;
    }
    _alignmentRetryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _alignmentRetryScheduled = false;
      if (mounted) {
        _alignToActive(animated: animated);
      }
    });
  }

  void _syncToActive({
    required bool immediate,
    required bool resetManualScroll,
  }) {
    if (!mounted || !widget.isPageVisible) {
      return;
    }
    if (resetManualScroll) {
      _resumeAutoScrollTimer?.cancel();
      _manualScrolling = false;
      _scrollStretch = 0;
    }
    if (_manualScrolling) {
      return;
    }
    _framePosition = widget.player.isScrubbing
        ? widget.player.positionListenable.value
        : widget.player.smoothPosition;
    final activeIndex = _activeIndexFor(_framePosition);
    final landscapeLayoutChanged =
        widget.landscape && activeIndex != _landscapeLayoutIndex;
    _setFrameState(
      position: _framePosition,
      activeIndex: activeIndex,
      animateMotion: !immediate,
    );
    if (landscapeLayoutChanged) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _alignToActive(animated: !immediate);
      });
    } else {
      _alignToActive(animated: !immediate);
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }

    if ((notification is ScrollStartNotification &&
            notification.dragDetails != null) ||
        (notification is UserScrollNotification &&
            notification.direction != ScrollDirection.idle)) {
      _pauseAutoScroll();
    } else if (notification is ScrollUpdateNotification &&
        notification.dragDetails != null) {
      if (!widget.landscape) _applyStretch(notification.scrollDelta ?? 0);
      _pauseAutoScroll();
    } else if (notification is ScrollEndNotification && _manualScrolling) {
      _settleStretch();
      _scheduleAutoScrollResume();
    }
    return false;
  }

  void _applyStretch(double delta) {
    final next = (delta * .9).clamp(-18.0, 18.0);
    if ((_scrollStretch - next).abs() < .4) {
      return;
    }
    setState(() => _scrollStretch = next);
  }

  void _settleStretch() {
    if (_scrollStretch == 0) {
      return;
    }
    setState(() => _scrollStretch = 0);
  }

  void _pauseAutoScroll() {
    _manualScrolling = true;
    _resumeAutoScrollTimer?.cancel();
  }

  void _scheduleAutoScrollResume() {
    _resumeAutoScrollTimer?.cancel();
    _resumeAutoScrollTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) {
        return;
      }
      _syncToActive(immediate: false, resetManualScroll: true);
    });
  }

  double _lineMotionPullFor(int index) {
    if (_motionFromIndex < 0 ||
        _motionToIndex < 0 ||
        _motionFromIndex == _motionToIndex) {
      return 0;
    }

    final rawProgress = _lineMotionController.value;
    if (rawProgress >= 1) {
      return 0;
    }

    final distanceFromTarget = (index - _motionToIndex).abs();
    final delay = (distanceFromTarget * .045).clamp(0.0, .28);
    final localProgress = rawProgress <= delay
        ? 0.0
        : ((rawProgress - delay) / (1 - delay)).clamp(0.0, 1.0).toDouble();
    final eased = const _LyricLineTensionCurve().transform(localProgress);
    final direction = (_motionToIndex - _motionFromIndex).sign.toDouble();
    final amplitude = 26.0 * math.exp(-distanceFromTarget * .32);
    return direction * amplitude * (1 - eased);
  }

  double _bottomBlurFor(int distance) {
    if (distance <= 3) {
      return 0;
    }
    return ((distance - 3) * .42).clamp(0.0, 1.6).toDouble();
  }

  Widget _lyricGestures(LyricLine line, Widget child) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onDoubleTap: () => widget.player.seek(line.time),
      onLongPress: () {
        Clipboard.setData(ClipboardData(text: line.text));
        Toast.success('已复制歌词');
      },
      child: child,
    );
  }

  Widget _buildLandscapeLyricList(List<LyricLine> lyrics) {
    final theme = Theme.of(context).textTheme;
    final textScaler = MediaQuery.textScalerOf(context);
    final compact = widget.compact;
    final activeStyle = theme.headlineMedium!.copyWith(
      color: Colors.white,
      fontSize: compact ? 26 : 34,
      height: 1.18,
      fontWeight: FontWeight.w900,
    );
    final inactiveStyle = theme.titleLarge!.copyWith(
      color: Colors.white.withValues(alpha: .34 * .72),
      fontSize: compact ? 18 : 24,
      height: 1.18,
      fontWeight: FontWeight.w800,
    );
    final secondaryStyle = theme.titleMedium!.copyWith(
      color: Colors.white.withValues(alpha: .54),
      fontSize: compact ? 13 : null,
      fontWeight: FontWeight.w700,
    );

    return LayoutBuilder(
      key: const Key('landscape-lyric-viewport'),
      builder: (context, constraints) {
        final size = constraints.biggest;
        if (size.isEmpty) return const SizedBox.shrink();
        if (_landscapeSize != size || _landscapeTextScaler != textScaler) {
          _landscapeSize = size;
          _landscapeTextScaler = textScaler;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _alignToActive(animated: false);
          });
        }

        // Keep the lower edge clear of the progress slider on taller screens.
        final bottomInset = 8 + ((size.height - 220) * .06).clamp(0.0, 16.0);
        final center = size.height / 2;
        return Padding(
          padding: EdgeInsets.only(bottom: bottomInset),
          child: NotificationListener<ScrollNotification>(
            onNotification: _handleScrollNotification,
            child: SingleChildScrollView(
              controller: _controller,
              padding: EdgeInsets.only(
                top: center,
                bottom: math.max(0.0, center - bottomInset),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var index = 0; index < lyrics.length; index++)
                    Padding(
                      padding: EdgeInsets.only(bottom: compact ? 8 : 9),
                      child: _buildLandscapeLyricLine(
                        index,
                        lyrics[index],
                        activeStyle,
                        inactiveStyle,
                        secondaryStyle,
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildLandscapeLyricLine(
    int index,
    LyricLine line,
    TextStyle activeStyle,
    TextStyle inactiveStyle,
    TextStyle secondaryStyle,
  ) {
    final active = index == _frameActiveIndex;
    // Keep row heights steady while the user is scrolling through the lyrics.
    final layoutActive = index == _landscapeLayoutIndex;
    final secondary = layoutActive
        ? _secondaryLyricText(line, widget.displayMode)
        : null;
    final style = (layoutActive ? activeStyle : inactiveStyle).copyWith(
      color: active ? activeStyle.color : inactiveStyle.color,
    );
    return KeyedSubtree(
      key: _lineKeys[index],
      child: _lyricGestures(
        line,
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (active || layoutActive)
              RepaintBoundary(
                key: layoutActive ? _landscapePrimaryKey : null,
                child: _LyricText(
                  line: line,
                  active: active,
                  position: _framePosition,
                  positionListenable: active ? _framePositionNotifier : null,
                  styleOverride: style,
                ),
              )
            else
              Text(line.text, style: inactiveStyle),
            if (secondary != null && secondary.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(secondary, style: secondaryStyle),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLyricList(List<LyricLine> lyrics) {
    return NotificationListener<ScrollNotification>(
      onNotification: _handleScrollNotification,
      child: SingleChildScrollView(
        controller: _controller,
        padding: const EdgeInsets.fromLTRB(0, 180, 0, 220),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var index = 0; index < lyrics.length; index++)
              Builder(
                builder: (context) {
                  final active = index == _frameActiveIndex;
                  final distance = index - _frameActiveIndex;
                  final nearby = distance.abs() <= 1;
                  final manualPull = !active
                      ? (_scrollStretch * (1 / (distance.abs() + 1))).clamp(
                          -10.0,
                          10.0,
                        )
                      : 0.0;
                  final motionPull = _lineMotionPullFor(index);
                  final pull = manualPull + motionPull;
                  final blur = _bottomBlurFor(distance);
                  final line = lyrics[index];
                  final secondaryText = _secondaryLyricText(
                    line,
                    widget.displayMode,
                  );
                  return KeyedSubtree(
                    key: _lineKeys[index],
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 220),
                      opacity: active ? 1 : (nearby ? .46 : .22),
                      child: ImageFiltered(
                        enabled: blur > 0,
                        imageFilter: ImageFilter.blur(
                          sigmaX: blur,
                          sigmaY: blur,
                        ),
                        child: TweenAnimationBuilder<double>(
                          tween: Tween(begin: 0, end: pull),
                          duration: const Duration(milliseconds: 280),
                          curve: const _LyricLineTensionCurve(),
                          builder: (context, animatedPull, child) {
                            return Transform.translate(
                              offset: Offset(0, animatedPull),
                              child: child,
                            );
                          },
                          child: _lyricGestures(
                            line,
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  RepaintBoundary(
                                    child: _LyricText(
                                      line: line,
                                      active: active,
                                      position: _framePosition,
                                      positionListenable: active
                                          ? _framePositionNotifier
                                          : null,
                                      reserveActiveLayout: true,
                                      textScale: widget.lyricScale,
                                    ),
                                  ),
                                  if (secondaryText != null &&
                                      secondaryText.isNotEmpty) ...[
                                    const SizedBox(height: 8),
                                    Text(
                                      secondaryText,
                                      style: Theme.of(context)
                                          .textTheme
                                          .titleMedium
                                          ?.copyWith(
                                            color: Colors.white.withValues(
                                              alpha: active ? .62 : .38,
                                            ),
                                            height: 1.28,
                                            fontWeight: FontWeight.w700,
                                            fontSize: 16 * widget.lyricScale,
                                          ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final lyrics = widget.lyrics;
    if (lyrics.isEmpty) {
      return Align(
        alignment: widget.landscape ? Alignment.centerLeft : Alignment.center,
        child: Text(
          widget.player.isLoadingLyrics ? '歌词加载中...' : '暂无歌词',
          style: Theme.of(context).textTheme.headlineSmall?.copyWith(
            color: widget.landscape
                ? Colors.white.withValues(alpha: .82)
                : Colors.white,
            fontWeight: widget.landscape ? FontWeight.w900 : FontWeight.w800,
          ),
        ),
      );
    }

    if (widget.landscape) return _buildLandscapeLyricList(lyrics);

    return ShaderMask(
      shaderCallback: (bounds) {
        return const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Colors.transparent,
            Colors.white,
            Colors.white,
            Colors.transparent,
          ],
          stops: [0, .14, .86, 1],
        ).createShader(bounds);
      },
      blendMode: BlendMode.dstIn,
      child: _buildLyricList(lyrics),
    );
  }
}

class _LyricText extends StatelessWidget {
  const _LyricText({
    required this.line,
    required this.active,
    required this.position,
    this.styleOverride,
    this.textAlign = TextAlign.start,
    this.singleLine = false,
    this.reserveActiveLayout = false,
    this.textScale = 1.0,
    this.positionListenable,
  });

  final LyricLine line;
  final bool active;
  final Duration position;
  final TextStyle? styleOverride;
  final TextAlign textAlign;
  final bool singleLine;
  final bool reserveActiveLayout;
  final double textScale;
  final ValueListenable<Duration>? positionListenable;

  @override
  Widget build(BuildContext context) {
    if (reserveActiveLayout && !singleLine && styleOverride == null) {
      return _buildReservedLayoutText(context);
    }

    final style =
        styleOverride ??
        Theme.of(context).textTheme.headlineMedium!.copyWith(
          color: Colors.white,
          fontSize: (active ? 34 : 27) * textScale,
          height: 1.24,
          fontWeight: active ? FontWeight.w900 : FontWeight.w800,
        );

    if (!active || line.words.isEmpty) {
      if (singleLine) {
        return Text(
          line.text,
          textAlign: textAlign,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.visible,
          style: style,
        );
      }
      return AnimatedDefaultTextStyle(
        duration: const Duration(milliseconds: 220),
        style: style,
        child: Text(
          line.text,
          textAlign: textAlign,
          maxLines: singleLine ? 1 : null,
          softWrap: !singleLine,
          overflow: singleLine ? TextOverflow.visible : TextOverflow.clip,
        ),
      );
    }

    if (singleLine) {
      final painter = _KaraokeLinePainter(
        line: line,
        position: position,
        positionListenable: positionListenable,
        style: style,
        baseColor: Colors.white.withValues(alpha: .34),
        activeColor: Colors.white,
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        textAlign: textAlign,
        maxLines: 1,
        maxWidth: double.infinity,
      );
      return CustomPaint(
        size: Size(painter.width, painter.height),
        painter: painter,
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = _KaraokeLinePainter(
          line: line,
          position: position,
          positionListenable: positionListenable,
          style: style,
          baseColor: Colors.white.withValues(alpha: .34),
          activeColor: Colors.white,
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          textAlign: textAlign,
          maxLines: singleLine ? 1 : null,
          maxWidth: constraints.maxWidth,
        );

        return CustomPaint(
          size: Size(constraints.maxWidth, painter.height),
          painter: painter,
        );
      },
    );
  }

  Widget _buildReservedLayoutText(BuildContext context) {
    final style = Theme.of(context).textTheme.headlineMedium!.copyWith(
      color: Colors.white,
      fontSize: 34 * textScale,
      height: 1.24,
      fontWeight: FontWeight.w900,
    );

    if (active && line.words.isNotEmpty) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final painter = _KaraokeLinePainter(
            line: line,
            position: position,
            positionListenable: positionListenable,
            style: style,
            baseColor: Colors.white.withValues(alpha: .34),
            activeColor: Colors.white,
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            textAlign: textAlign,
            maxLines: null,
            maxWidth: constraints.maxWidth,
          );

          return CustomPaint(
            size: Size(constraints.maxWidth, painter.height),
            painter: painter,
          );
        },
      );
    }

    return Text(
      line.text,
      textAlign: textAlign,
      style: style,
      overflow: TextOverflow.clip,
    );
  }
}

class _KaraokeLinePainter extends CustomPainter {
  _KaraokeLinePainter({
    required this.line,
    required this.position,
    required this.style,
    required this.baseColor,
    required this.activeColor,
    required this.textDirection,
    required this.textScaler,
    required this.textAlign,
    required this.maxLines,
    required this.maxWidth,
    this.positionListenable,
  }) : super(repaint: positionListenable) {
    _textPainter = TextPainter(
      text: TextSpan(
        text: line.text,
        style: style.copyWith(color: baseColor),
      ),
      textDirection: textDirection,
      textScaler: textScaler,
      textAlign: textAlign,
      maxLines: maxLines,
    )..layout(maxWidth: maxLines == 1 ? double.infinity : maxWidth);
    _highlightPainter = TextPainter(
      text: TextSpan(
        text: line.text,
        style: style.copyWith(color: activeColor),
      ),
      textDirection: textDirection,
      textScaler: textScaler,
      textAlign: textAlign,
      maxLines: maxLines,
    )..layout(maxWidth: maxLines == 1 ? double.infinity : maxWidth);
  }

  final LyricLine line;
  final Duration position;
  final ValueListenable<Duration>? positionListenable;
  final TextStyle style;
  final Color baseColor;
  final Color activeColor;
  final TextDirection textDirection;
  final TextScaler textScaler;
  final TextAlign textAlign;
  final int? maxLines;
  final double maxWidth;
  late final TextPainter _textPainter;
  late final TextPainter _highlightPainter;

  double get width => _textPainter.width;

  double get height => _textPainter.height;

  @override
  void paint(Canvas canvas, Size size) {
    _textPainter.paint(canvas, Offset.zero);

    var start = 0;
    for (final word in line.words) {
      final end = start + word.text.length;
      final progress = _wordProgress(word);
      if (progress > 0) {
        _paintWordProgress(canvas, start, end, progress);
      }
      start = end;
    }
  }

  double _wordProgress(LyricWord word) {
    final currentPosition = positionListenable?.value ?? position;
    if (currentPosition < word.time) {
      return 0;
    }
    final durationMs = word.duration.inMilliseconds;
    if (durationMs <= 0) {
      return 1;
    }
    final elapsed = currentPosition.inMilliseconds - word.time.inMilliseconds;
    return (elapsed / durationMs).clamp(0, 1).toDouble();
  }

  void _paintWordProgress(Canvas canvas, int start, int end, double progress) {
    final selection = TextSelection(baseOffset: start, extentOffset: end);
    final boxes = _textPainter.getBoxesForSelection(selection);
    if (boxes.isEmpty) {
      return;
    }

    for (final box in boxes) {
      final rect = box.toRect();
      final width = rect.width * progress.clamp(0, 1);
      if (width <= 0) {
        continue;
      }

      canvas.save();
      canvas.clipRect(Rect.fromLTWH(rect.left, rect.top, width, rect.height));
      _highlightPainter.paint(canvas, Offset.zero);
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(covariant _KaraokeLinePainter oldDelegate) {
    return oldDelegate.position != position ||
        oldDelegate.line != line ||
        oldDelegate.style != style ||
        oldDelegate.baseColor != baseColor ||
        oldDelegate.activeColor != activeColor ||
        oldDelegate.textDirection != textDirection ||
        oldDelegate.textScaler != textScaler ||
        oldDelegate.textAlign != textAlign ||
        oldDelegate.maxLines != maxLines ||
        oldDelegate.maxWidth != maxWidth;
  }
}

class _Progress extends StatelessWidget {
  const _Progress({
    required this.player,
    this.bright = false,
    this.compact = false,
  });

  final PlayerController player;
  final bool bright;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: player.positionListenable,
      builder: (context, _) {
        final max = player.duration.inMilliseconds <= 0
            ? 1.0
            : player.duration.inMilliseconds.toDouble();
        final value = player.smoothPosition.inMilliseconds
            .clamp(0, max.toInt())
            .toDouble();
        final textColor = bright
            ? Colors.white.withValues(alpha: .64)
            : Theme.of(context).colorScheme.onSurfaceVariant;

        return Column(
          children: [
            SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: compact ? 3 : 5,
                thumbShape: RoundSliderThumbShape(
                  enabledThumbRadius: compact ? 4 : 5,
                ),
                overlayShape: RoundSliderOverlayShape(
                  overlayRadius: compact ? 10 : 14,
                ),
                activeTrackColor: bright
                    ? Colors.white.withValues(alpha: .86)
                    : Theme.of(context).colorScheme.primary,
                inactiveTrackColor: bright
                    ? Colors.white.withValues(alpha: .25)
                    : Theme.of(context).colorScheme.surfaceContainerHighest,
                thumbColor: Colors.white,
              ),
              child: Slider(
                value: value,
                max: max,
                onChanged: (value) =>
                    player.previewSeek(Duration(milliseconds: value.round())),
                onChangeEnd: (value) =>
                    player.seek(Duration(milliseconds: value.round())),
              ),
            ),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: compact ? 2 : 4),
              child: Row(
                children: [
                  Text(
                    formatDuration(player.smoothPosition),
                    style: TextStyle(
                      color: textColor,
                      fontSize: compact ? 12 : null,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    formatDuration(player.duration),
                    style: TextStyle(
                      color: textColor,
                      fontSize: compact ? 12 : null,
                    ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.player,
    required this.onQueue,
    this.resolution,
    this.editing = false,
    this.bright = false,
    this.landscape = false,
  });

  final PlayerController player;
  final VoidCallback onQueue;
  final QuickActionResolution? resolution;
  final bool editing;
  final bool bright;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    final color = bright
        ? Colors.white
        : Theme.of(context).colorScheme.onSurface;

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 360;
        final dense = constraints.maxHeight < 260;
        final tight = constraints.maxHeight < 220;
        final edgeButtonSize = landscape
            ? playerControlTargetSize
            : tight
            ? 30.0
            : (dense ? 34.0 : (compact ? 40.0 : 44.0));
        final edgeIconSize = landscape
            ? 24.0
            : (dense ? 21.0 : (compact ? 24.0 : 27.0));
        final skipButtonSize = landscape
            ? playerControlTargetSize
            : (dense ? 42.0 : (compact ? 50.0 : 56.0));
        final skipIconSize = landscape
            ? 34.0
            : (dense ? 33.0 : (compact ? 40.0 : 46.0));
        final playButtonSize = landscape
            ? playerPlayTargetSize
            : (dense ? 58.0 : (compact ? 72.0 : 82.0));
        final playIconSize = landscape
            ? 44.0
            : (dense ? 46.0 : (compact ? 56.0 : 64.0));
        final gap = landscape ? 0.0 : (dense ? 3.0 : (compact ? 5.0 : 9.0));
        final quickActions = resolution?.actions ?? const <PlayerAction>[];
        // 优先级靠前的动作贴近核心键，在左右两侧交替放置。
        final leadingQuickActions = [
          for (var i = quickActions.length - 1; i >= 0; i--)
            if (i.isEven) quickActions[i],
        ];
        final trailingQuickActions = [
          for (var i = 1; i < quickActions.length; i += 2) quickActions[i],
        ];
        Widget quickBar(List<PlayerAction> actions) => PlayerQuickActionBar(
          actions: actions,
          player: player,
          size: playerControlTargetSize,
          color: color,
          editing: editing,
          onQualitySelected: (quality) => _applyAudioQuality(player, quality),
        );

        final sideWidth = playerControlTargetSize * leadingQuickActions.length;
        final core = Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox.square(
              dimension: edgeButtonSize,
              child: IconButton(
                tooltip: player.playbackModeLabel,
                color: color,
                iconSize: edgeIconSize,
                padding: EdgeInsets.zero,
                onPressed: () {
                  player.cyclePlaybackMode();
                  Toast.show(
                    '已切换到${player.playbackModeLabel}',
                    duration: const Duration(milliseconds: 1100),
                  );
                },
                icon: Icon(_playbackModeIcon(player.playbackMode)),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: skipButtonSize,
              child: IconButton(
                tooltip: '上一首',
                color: color,
                iconSize: skipIconSize,
                padding: EdgeInsets.zero,
                onPressed: player.previous,
                icon: const Icon(Icons.skip_previous_rounded),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: playButtonSize,
              child: IconButton(
                tooltip: player.isPlaying ? '暂停' : '播放',
                color: color,
                padding: EdgeInsets.zero,
                onPressed: player.isPreparing ? null : player.togglePlay,
                iconSize: playIconSize,
                icon: player.isPreparing
                    ? SizedBox.square(
                        dimension: compact ? 24 : 28,
                        child: const CircularProgressIndicator(
                          strokeWidth: 3,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        player.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: skipButtonSize,
              child: IconButton(
                tooltip: '下一首',
                color: color,
                iconSize: skipIconSize,
                padding: EdgeInsets.zero,
                onPressed: player.next,
                icon: const Icon(Icons.skip_next_rounded),
              ),
            ),
            SizedBox(width: gap),
            SizedBox.square(
              dimension: edgeButtonSize,
              child: IconButton(
                tooltip: '播放列表',
                color: color,
                iconSize: edgeIconSize,
                padding: EdgeInsets.zero,
                onPressed: onQueue,
                icon: const Icon(Icons.queue_music_rounded),
              ),
            ),
          ],
        );
        if (!landscape || constraints.maxWidth < playerCoreControlsWidth) {
          return FittedBox(fit: BoxFit.scaleDown, child: core);
        }
        return Center(
          child: Row(
            key: const Key('player-landscape-control-row'),
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              SizedBox(
                width: sideWidth,
                child: Align(
                  alignment: Alignment.centerRight,
                  child: quickBar(leadingQuickActions),
                ),
              ),
              core,
              SizedBox(
                width: sideWidth,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: quickBar(trailingQuickActions),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  IconData _playbackModeIcon(PlaybackMode mode) {
    return switch (mode) {
      PlaybackMode.playlistLoop => Icons.repeat_rounded,
      PlaybackMode.shuffle => Icons.shuffle_rounded,
      PlaybackMode.singleLoop => Icons.repeat_one_rounded,
    };
  }
}

class _GlassIconButton extends StatelessWidget {
  const _GlassIconButton({
    required this.tooltip,
    required this.onPressed,
    required this.icon,
  });

  final String tooltip;
  final VoidCallback? onPressed;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: Colors.white.withValues(alpha: .14),
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: IconButton(
          color: Colors.white,
          onPressed: onPressed,
          icon: Icon(icon),
        ),
      ),
    );
  }
}

bool _canComment(Song song) =>
    song.source == SongSource.kugou &&
    (song.albumAudioId ?? song.id).isNotEmpty;

void _openComments(BuildContext context, PlayerController player, Song song) {
  Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) =>
          CommentPage(api: player.api, mixsongid: song.albumAudioId ?? song.id),
    ),
  );
}

class _SongActionsRow extends StatelessWidget {
  const _SongActionsRow({
    required this.player,
    required this.song,
    required this.actions,
    required this.editing,
  });
  final PlayerController player;
  final Song song;
  final List<PlayerAction> actions;
  final bool editing;

  @override
  Widget build(BuildContext context) {
    Widget buttons(List<PlayerActionId> ids) => PlayerQuickActionBar(
      actions: [
        for (final id in ids)
          for (final action in actions)
            if (action.id == id && action.available(player, song)) action,
      ],
      player: player,
      size: 48,
      color: Colors.white,
      editing: editing,
      onQualitySelected: (quality) => _applyAudioQuality(player, quality),
    );
    return Row(
      children: [
        if (_canComment(song))
          SizedBox.square(
            dimension: 48,
            child: IconButton(
              tooltip: '评论',
              color: Colors.white.withValues(alpha: .82),
              iconSize: 21,
              onPressed: editing
                  ? null
                  : () => _openComments(context, player, song),
              icon: const Icon(Icons.chat_bubble_outline_rounded),
            ),
          ),
        buttons([PlayerActionId.addToPlaylist]),
        const Spacer(),
        buttons([PlayerActionId.audioQuality, PlayerActionId.audioEffects]),
      ],
    );
  }
}

class _PageDots extends StatelessWidget {
  const _PageDots({required this.page});

  final int page;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: List.generate(2, (index) {
          final active = index == page;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            width: active ? 18 : 7,
            height: 7,
            margin: const EdgeInsets.symmetric(horizontal: 4),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: active ? .86 : .32),
              borderRadius: BorderRadius.circular(99),
            ),
          );
        }),
      ),
    );
  }
}
