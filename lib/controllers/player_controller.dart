import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';
import '../models/loudness_data.dart';
import '../models/music_models.dart';
import '../models/personal_fm_models.dart';
import '../services/audio_effects_service.dart';
import '../services/artwork_cache_service.dart';
import '../services/cache_service.dart';
import '../services/cloud_listening_service.dart';
import '../services/cloud_playback_sync_service.dart';
import '../services/desktop_lyrics_service.dart';
import '../services/music_api.dart';
import '../services/music_audio_handler.dart';
import '../services/network_status.dart';
import '../services/shared_playback_source.dart';
import '../services/listening_session.dart';
import '../services/playback_failure.dart';
import '../services/playback_history_service.dart';
import '../services/playback_loudness.dart';
import '../services/playback_phase.dart';
import '../services/personal_fm_session.dart';
import '../services/playback_stats_service.dart';
import '../services/transition_coordinator.dart';
import '../services/volume_normalization_service.dart';
import 'download_controller.dart';

/// 睡眠定时器的 UI 状态切片，避免每秒倒计时通知整个播放器。
class SleepTimerUiState {
  const SleepTimerUiState({
    this.remaining,
    this.finishCurrentSong = false,
    this.finishOption = false,
    this.sheetFinishSong = false,
  });

  final Duration? remaining;
  final bool finishCurrentSong;
  final bool finishOption;
  final bool sheetFinishSong;

  bool get active =>
      (remaining != null && remaining! > Duration.zero) || finishCurrentSong;
  bool get finishSongSelected => finishCurrentSong || finishOption;
  bool get sheetSelection => finishSongSelected || (!active && sheetFinishSong);

  @override
  bool operator ==(Object other) =>
      other is SleepTimerUiState &&
      other.remaining == remaining &&
      other.finishCurrentSong == finishCurrentSong &&
      other.finishOption == finishOption &&
      other.sheetFinishSong == sheetFinishSong;

  @override
  int get hashCode =>
      Object.hash(remaining, finishCurrentSong, finishOption, sheetFinishSong);
}

/// 待播列表的一行：歌曲，以及它来自手动插播、回听暂存还是候选池。
class PersonalFmUpcomingItem {
  const PersonalFmUpcomingItem({
    required this.song,
    this.isManual = false,
    this.isFromHistory = false,
    this.selection,
  });

  final Song song;
  final PersonalFmSelection? selection;

  /// 用户用「添加到播放队列」临时插入的歌曲。
  final bool isManual;

  /// 回听后暂存的前进项，播完这一条才回到候选池。
  final bool isFromHistory;
}

/// 一次即将提交的 FM 候选。提交成功前不消耗候选、不发反馈。
typedef PersonalFmSelection = ({
  PersonalFmSession session,
  PersonalFmTrack track,
  PersonalFmTrackSource? source,
});

class _PreparedNextSource {
  const _PreparedNextSource({
    required this.song,
    required this.songKey,
    required this.ownerEntryId,
    required this.queueRevision,
    required this.requestRevision,
    required this.requestedQuality,
    required this.url,
    required this.quality,
    this.fm,
    this.loudness,
    this.isLocal = false,
  });

  final Song song;
  final String songKey;
  final int ownerEntryId;
  final int queueRevision;
  final int requestRevision;
  final AudioQuality requestedQuality;
  final String url;
  final AudioQuality quality;
  final PersonalFmSelection? fm;
  final LoudnessData? loudness;

  /// 地址来自本地文件（已下载 / 播放缓存 / 本地音乐）而非网络。
  /// 决定 [PlayerController._resolveSource] 是否把它当网络地址再次缓存。
  final bool isLocal;
}

/// 已追加为原生第二子源、等待过界的下一曲。
///
/// 与 [_PreparedNextSource] 的区别：后者是纯缓存（不碰播放器），本类代表
/// **已经改动原生播放列表**的状态，因此必须在任何失效路径上撤销。
class _ArmedNextSource {
  const _ArmedNextSource({
    required this.song,
    required this.songKey,
    required this.ownerEntryId,
    required this.queueRevision,
    required this.requestRevision,
    required this.requestedQuality,
    required this.quality,
    required this.url,
    this.fm,
    this.loudness,
    this.isLocal = false,
  });

  final Song song;
  final String songKey;
  final int ownerEntryId;
  final int queueRevision;
  final int requestRevision;
  final AudioQuality requestedQuality;
  final AudioQuality quality;
  final String url;
  final PersonalFmSelection? fm;
  final LoudnessData? loudness;

  /// 地址来自本地文件（已下载 / 播放缓存 / 本地音乐）而非网络。
  /// 提交时用它保护 LRU 不删掉正在播放的缓存文件。
  final bool isLocal;
}

/// 一次点击解析出的播放源。resolve 阶段只解析，绝不触碰播放器。
class _ResolvedSource {
  const _ResolvedSource({
    required this.url,
    required this.quality,
    this.loudness,
    this.networkUrl,
    this.isLocal = false,
  });

  final String url;
  final AudioQuality quality;
  final LoudnessData? loudness;

  /// 网络地址；非空时提交后进入播放缓存，本地文件为 null。
  final String? networkUrl;

  /// 来自已下载文件或播放缓存。
  final bool isLocal;
}

/// resolve 阶段发现意图已被取代：播放器必须保持原样。
class _LoadSuperseded implements Exception {
  const _LoadSuperseded();

  @override
  String toString() => '加载已被更新的播放意图取代';
}

enum PlaybackMode { playlistLoop, shuffle, singleLoop }

class AudioEffectPreset {
  const AudioEffectPreset({required this.name, required this.levels});

  final String name;
  final List<int> levels;
}

class PlayerController extends ChangeNotifier {
  static const _listenTimeSettingKey = 'settings.add_listening_time_enabled';
  static const _audioQualitySettingKey = 'settings.audio_quality';
  static const _equalizerEnabledSettingKey = 'settings.equalizer_enabled';
  static const _equalizerLevelsSettingKey = 'settings.equalizer_levels';
  static const _equalizerPresetSettingKey = 'settings.equalizer_preset';
  static const _bassBoostEnabledSettingKey = 'settings.bass_boost_enabled';
  static const _bassBoostStrengthSettingKey = 'settings.bass_boost_strength';
  static const _audioInterruptionEnabledSettingKey =
      'settings.audio_interruption_enabled';
  static const _autoResumeAfterInterruptionSettingKey =
      'settings.auto_resume_after_interruption';
  static const _autoPlayOnDeviceConnectedSettingKey =
      'settings.auto_play_on_device_connected';
  static const _playbackSpeedSettingKey = 'settings.playback_speed';
  static const _desktopLyricsEnabledSettingKey =
      'settings.desktop_lyrics_enabled';
  static const _desktopLyricsSettingsKey = 'settings.desktop_lyrics_settings';
  static const _smartQualitySettingKey = 'settings.smart_quality_enabled';
  static const _volumeNormEnabledSettingKey =
      'settings.volume_normalization_enabled';
  static const _volumeNormRefLufsSettingKey =
      'settings.volume_normalization_ref_lufs';
  static const _manualLyricCandidatesSettingKey =
      'settings.manual_lyric_candidates';
  static const _defaultEqualizerLevels = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0];
  static const equalizerPresets = [
    AudioEffectPreset(name: '平直', levels: _defaultEqualizerLevels),
    AudioEffectPreset(
      name: '流行',
      levels: [0, 250, 450, 350, 100, -100, 50, 300, 450, 500],
    ),
    AudioEffectPreset(
      name: '摇滚',
      levels: [500, 350, 150, -100, -250, -150, 150, 350, 550, 650],
    ),
    AudioEffectPreset(
      name: '人声',
      levels: [-250, -150, 0, 250, 500, 550, 350, 100, -100, -200],
    ),
    AudioEffectPreset(
      name: '低音',
      levels: [750, 650, 500, 250, 0, -100, -150, -200, -250, -300],
    ),
    AudioEffectPreset(
      name: '古典',
      levels: [350, 250, 100, 0, 150, 250, 300, 350, 250, 100],
    ),
    AudioEffectPreset(
      name: '电子',
      levels: [650, 450, 120, -120, -180, 100, 350, 550, 650, 700],
    ),
  ];

  /// 下载控制器（由 main.dart 在创建后注入，供 UI 访问下载功能）。
  DownloadController? downloadController;
  Future<NetworkStatus> Function() networkStatus = readNetworkStatus;

  /// 缓存服务（由 main.dart 在创建后注入，用于歌词等缓存）。
  CacheService? cacheService;

  /// 单调时钟：所有超时/冷却都用它，避免系统时间跳变改变行为。
  final Stopwatch _transitionClock = Stopwatch()..start();

  PlayerController(
    this._api,
    this._audioHandler, {
    this.cloudListening,
    this.cloudPlaybackSync,
  }) {
    _api.personalFmAccountRevision.addListener(_onFmOwnerChanged);
    AppConfig.apiSourceRevision.addListener(_onFmOwnerChanged);
    unawaited(_restoreSettings());
    _audioHandler.attachTransportControls(
      onNext: next,
      onPrevious: previous,
      onSeek: seek,
      onResumeCompleted: () => _fmCompleted ? next() : null,
    );
    _audioHandler.onPlaybackIntent = (playing) {
      _cancelAutomaticResume();
      if (!playing) {
        // 暂停也撤销尚在解析/加载中的播放，防止加载完成后反手拉起。
        ++_playRequestGeneration;
        _transitions.invalidateWork();
        isPreparing = false;
        _preparingSongKey = null;
        notifyListeners();
      }
    };
    _desktopLyrics.setVisibilityChangedHandler(_handleDesktopLyricsVisibility);
    _positionSub = audioPlayer.positionStream.listen((value) {
      if (!_isSeeking && !isPreparing && _ownsPlaybackWindow) {
        _setPositionBase(audioPlayer.position, playing: isPlaying);
      }
      _sampleListening(value, canAdvance: _canAdvanceListening);
      _noteProgressTick(value);
      _maybeSyncDesktopLyricFromPosition();
      // 预加载歌曲：临近结束（≤30s）时后台预解析下一曲播放地址。
      // 宽判据：武装后原生是两子源，严格单子源判据会让整个窗口停摆。
      if (isPlaying && !_isSeeking && !isPreparing && _ownsPlaybackWindow) {
        unawaited(
          _prepareNextSourceIfNeeded().then((_) => _armNextSourceIfNeeded()),
        );
      }
      // 兜底：just_audio 在 seek 窗口内会丢弃**所有**位置不连续事件（含真实
      // 过界），若边界事件被吞掉，这里按原生事实补一次提交，避免永久停在
      // 两子源、且已播完的 A 一直不被摘除。
      // 此时用 sequenceState 是安全的：事件虽被吞，但 currentIndex 仍会经
      // playbackEventStream 的另一个订阅（just_audio.dart:324）更新到位。
      if (_armedNext != null && !_isSeeking && !isPreparing) {
        final sequence = audioPlayer.sequenceState;
        if (sequence.sequence.length == 2 &&
            sequence.currentIndex == 1 &&
            identical(sequence.currentSource?.tag, _armedNext!.song)) {
          unawaited(_onNativeBoundary(null));
        }
      }
      // 位置高频更新通过 positionListenable 发送，避免触发全局 ChangeNotifier。
    });
    _playbackEventSub = audioPlayer.playbackEventStream.listen(
      _onPlaybackEvent,
    );
    _stateSub = audioPlayer.playerStateStream.listen((value) {
      final wasPlaying = isPlaying;
      isPlaying = value.playing;
      isBuffering =
          value.processingState == ProcessingState.loading ||
          value.processingState == ProcessingState.buffering;
      if (!_isSeeking && !isPreparing && _ownsPlaybackWindow) {
        _setPositionBase(audioPlayer.position, playing: isPlaying);
      }
      if (!isPreparing &&
          isPlaying &&
          value.processingState == ProcessingState.ready) {
        _playbackLoudness.startPlayback();
      }
      _sampleListening(
        audioPlayer.position,
        canAdvance:
            value.playing &&
            value.processingState == ProcessingState.ready &&
            !_isSeeking &&
            !_isScrubbing &&
            !isPreparing &&
            _ownsPlaybackWindow,
      );
      if (isPlaying && value.processingState == ProcessingState.ready) {
        _resumePendingPlaybackCache();
      } else {
        _pausePendingPlaybackCache();
      }
      _syncDesktopPlayState();
      if (!wasPlaying && isPlaying && currentEntryId != null) {
        _traceTransition('play_confirmed');
        _replenishPersonalFm();
      }
      notifyListeners();
    });
    _androidAudioSessionSub = audioPlayer.androidAudioSessionIdStream.listen((
      sessionId,
    ) {
      _androidAudioSessionId = sessionId;
      if (sessionId != null && sessionId > 0) {
        final waiting = _startupSession;
        if (waiting != null && !waiting.isCompleted) waiting.complete();
      }
      unawaited(_refreshEqualizerConfig());
      unawaited(_applyEqualizer());
      unawaited(_applyBassBoost());
      unawaited(_applyVolumeNormalization(reason: 'session'));
    });
    _playlistSequenceSub = audioPlayer.sequenceStateStream.listen((state) {
      unawaited(_onPlaylistSequenceChanged(state));
    });
    // 常驻订阅：positionDiscontinuityStream 用 pairwise() 比较，订阅过晚会
    // 丢掉用于配对的第一个事件，导致第一次过界检测不到。
    _boundarySub = _audioHandler.boundaryStream.listen((event) {
      unawaited(_onNativeBoundary(event));
    });
    _playerErrorSub = audioPlayer.errorStream.listen((error) {
      if (_disposed || isPreparing) return;
      _traceTransition(
        'player_error',
        detail: 'code=${error.code} index=${error.index}',
      );
      errorMessage = '播放失败（${error.code}），请重试';
      notifyListeners();
      unawaited(_recoverFromPlaybackError(error));
    });
    unawaited(_setupAudioSessionListeners());
  }

  final MusicApi _api;
  final MusicAudioHandler _audioHandler;
  final CloudListeningService? cloudListening;
  final CloudPlaybackSyncService? cloudPlaybackSync;
  final AudioEffectsService _audioEffects = AudioEffectsService();
  final DesktopLyricsService _desktopLyrics = DesktopLyricsService();
  final PlaybackHistoryService _historyService = PlaybackHistoryService();
  final PlaybackStatsService _statsService = PlaybackStatsService();
  ListeningSessionTracker? _listeningTracker;
  Song? _listeningSong;

  // ===== 私人 FM / 红心电台 =====
  /// 当前会话。null 表示普通播放，没有任何 FM 状态。
  PersonalFmSession? _fmSession;

  /// 已提交的 FM 曲目。离曲时据此捕获「哪一首、第几秒、是否自然完播」。
  PersonalFmTrack? _fmCurrent;

  /// 已提交 FM 曲目对应的播放实例号。离曲时清空，天然完成一次上报去重。
  int? _fmEntry;

  /// 已登记的「不喜欢」：离曲时用 `garbage` 代替该次 `play`。
  bool _fmDislikedCurrent = false;

  static const int maxPersonalFmInserts = 5;
  final List<PersonalFmTrack> _fmInserts = [];
  List<PersonalFmSelection> _fmQueueEntries = const [];
  PersonalFmSelection? _fmMediaNext;
  PersonalFmSelection? _fmSelectionLoading;
  Future<void>? _fmSelectionLoad;
  int? _fmSelectionSerial;
  bool _fmCompleted = false;
  bool _fmCommitting = false;
  _ResolvedSource? _committedSource;
  ({Duration position, bool playing, int? entry})? _replacementCheckpoint;

  bool _listeningCanReport = false;
  DateTime? _listeningStartedAt;

  AudioPlayer get audioPlayer => _audioHandler.audioPlayer;

  MusicApi get api => _api;

  late final StreamSubscription<Duration> _positionSub;
  late final StreamSubscription<PlaybackEvent> _playbackEventSub;
  late final StreamSubscription<PlayerState> _stateSub;
  late final StreamSubscription<int?> _androidAudioSessionSub;
  StreamSubscription<AudioInterruptionEvent>? _interruptionSub;
  StreamSubscription<void>? _becomingNoisySub;

  /// 打断开始时是否正在播放：恢复播放只针对被系统打断的情况，
  /// 用户手动暂停后再被打断（其他 App 抢焦点）不自动恢复。
  bool _wasPlayingOnInterruptionBegin = false;
  bool _isDucked = false;
  double _normalizationVolume = 1.0;

  void _cancelAutomaticResume() {
    _autoResumeTimer?.cancel();
    _autoResumeTimer = null;
    _wasPlayingOnInterruptionBegin = false;
    _setDucked(false);
  }

  void _setDucked(bool ducked) {
    if (_isDucked == ducked) return;
    _isDucked = ducked;
    unawaited(_applyPlaybackVolume());
  }

  Future<void> _applyPlaybackVolume() =>
      audioPlayer.setVolume(_normalizationVolume * (_isDucked ? 0.5 : 1.0));
  StreamSubscription<AudioDevicesChangedEvent>? _devicesChangedSub;
  final Stopwatch _positionClock = Stopwatch();

  // ===== 播放会话持久化（接续播放） =====
  // 只记录队列与当前歌曲，不保存播放进度：会话仅在切歌/换队列/切模式时
  // 写入一次（脏标记防重复），显著降低磁盘 IO 与功耗。
  static const _playbackSessionCacheKey = 'cache_playback_session';
  static const _resumePlaybackSettingKey = 'settings.resume_playback_enabled';
  bool resumePlaybackEnabled = true;
  bool _playbackSessionRestored = false;
  bool _playbackSessionDirty = false;
  Timer? _sessionSaveTimer;

  // ===== 预加载歌曲（下一曲预解析） =====
  static const _gaplessPlaybackSettingKey = 'settings.gapless_playback_enabled';
  bool gaplessPlaybackEnabled = true;
  _PreparedNextSource? _preparedNext;
  bool _preparingNextSource = false;
  int _prepareNextSerial = 0;

  /// 预解析失败后的冷却期，**按下一曲 key 记录**，避免在 30 秒窗口内每个
  /// position 刻度都重试同一首已确认失败的曲目。
  ///
  /// 按 key 而非全局：`_clearPreparedNext()` 有约 12 个调用点（切播放模式、
  /// 刷新队列、换音质、关开关……），全局冷却会被这些**与失败曲目无关**的
  /// 操作清空，使下一个刻度立刻重试同一首失败曲。
  ///
  /// 用单调时钟计时：系统时间被调整不应改变退避时长。
  final Map<String, Duration> _prepareNextCooldownUntil = {};

  // ===== 无缝播放（原生边界交接） =====
  static const _realGaplessSettingKey =
      'settings.real_gapless_playback_enabled';

  /// 真正的无缝播放开关。**默认关闭**：它把下一曲追加为原生第二子源，
  /// 行为面比「预加载歌曲」大得多，需要实机验收后才应默认开启。
  ///
  /// 门禁：仅在 [gaplessPlaybackEnabled]（预加载歌曲）开启时才能生效——
  /// 没有预解析结果就没有可追加的地址。见 [realGaplessActive]。
  bool realGaplessPlaybackEnabled = false;

  /// 已武装（已追加为第二子源）的下一曲。一次性令牌，兼作幂等锁。
  _ArmedNextSource? _armedNext;

  /// 过界处理在途。**必须有这个独立标志**：`_armedNext` 在 `_onNativeBoundary`
  /// 里会在第一个 await 之前就被置空，此时若另一条路径（事件 + positionStream
  /// 兜底可能同时触发）再进来，`_armedNext == null` 会被误判为「未认领的过界」，
  /// 进而 `_dropArmedNext()` 移除 index 1——那正是**正在播放的 B**。
  bool _handlingBoundary = false;

  /// 武装调用在途（`addAudioSource` 是异步的）。
  bool _armingNextSource = false;

  /// 武装完成的单调时间戳；用于度量「武装 → 原生过界」的间隔。
  int? _armedAtUs;

  /// 收到原生过界事件的单调时间戳；用于度量 Dart 侧提交+摘除的耗时。
  int? _boundaryAtUs;

  /// 武装失败后的冷却，按曲目 key 记录，避免每个刻度重试注定失败的追加。
  final Map<String, Duration> _armNextCooldownUntil = {};

  /// 原生过界事件订阅。必须常驻：该流用 `pairwise()` 比较，订阅过晚会
  /// 丢掉用于配对的第一个事件。
  StreamSubscription<PositionDiscontinuity>? _boundarySub;

  /// 无缝播放当前是否**实际生效**（开关 + 预加载 + 平台 + 单曲循环门禁）。
  ///
  /// 平台门禁：原生自动过渡在 Android（ExoPlayer）已核实；Darwin 的
  /// `concatenatingInsertAll` / `concatenatingRemoveRange` 在 just_audio 源码中
  /// 标注 `// Untested`，故未实测平台不武装。
  bool get realGaplessActive =>
      realGaplessPlaybackEnabled &&
      gaplessPlaybackEnabled &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android &&
      (isPersonalFmActive || playbackMode != PlaybackMode.singleLoop);

  final _transitions = TransitionCoordinator();
  int? get currentEntryId => _transitions.committedEntry?.id;
  int get normalizationGeneration => _playbackLoudness.generation;

  /// Read-only view of the coordinator generation, for invariant tests and
  /// diagnostics. The loudness window must always report the same value.
  @visibleForTesting
  int get leaseGenerationForTest => _transitions.generation;

  /// 已排入播放缓存的歌曲（30 秒延迟**之前**的待定态）。仅用于测试断言
  /// 「过界提交后缓存确实被排入」，不参与任何播放决策。
  @visibleForTesting
  Song? get pendingPlayCacheSongForTest => _pendingPlayCacheSong;

  /// 排入播放缓存时使用的地址；用于断言本地候选不会被当成网络地址。
  @visibleForTesting
  String? get pendingPlayCacheUrlForTest => _pendingPlayCacheUrl;
  StreamSubscription<SequenceState>? _playlistSequenceSub;
  IndexedAudioSource? _activePlaylistSource;
  int _playlistLoadRevision = 0;

  /// 已提交音源的本地文件路径；网络音源为 null。
  ///
  /// 用途：播放器报错时判断「当前这条是不是本地文件」，从而走
  /// 作废本地音源→改走网络的恢复（与 [_playSong] 的替换失败回退同一套）。
  String? _committedLocalPath;

  /// 正在恢复的曲目 key，防止同一条错误反复触发重载。
  String? _recoveringErrorFor;
  Future<void> _sourceLoadChain = Future<void>.value();
  int _committedQueueIndex = -1;
  DateTime? _lastMediaEventTime;
  StreamSubscription<PlayerException>? _playerErrorSub;
  final _random = math.Random();
  Timer? _playCacheDelayTimer;
  Song? _pendingPlayCacheSong;
  AudioQuality? _pendingPlayCacheQuality;
  String? _pendingPlayCacheUrl;
  LoudnessData? _pendingPlayCacheLoudness;
  int _seekSerial = 0;
  bool _isSeeking = false;
  bool _isScrubbing = false;
  bool _isAppForeground = true;
  bool _desktopLyricsPreviewVisible = false;

  Song? currentSong;
  List<Song> queue = const [];
  List<LyricLine> lyrics = const [];
  PlaybackMode playbackMode = PlaybackMode.playlistLoop;
  Duration position = Duration.zero;
  Duration duration = Duration.zero;
  bool isPlaying = false;
  bool isBuffering = false;
  bool isPreparing = false;

  /// Derived, read-only playback phase. Never written by the controller: it is
  /// a projection of state the controller already owns (see
  /// `lib/services/playback_phase.dart`).
  PlaybackPhase get playbackPhase => resolvePlaybackPhase(
    PlaybackPhaseInput(
      hasSong: currentSong != null,
      isPreparing: isPreparing,
      isPlaying: isPlaying,
      isBuffering: isBuffering,
      isSeeking: _isSeeking || _isScrubbing,
      hasError: errorMessage != null,
      stalled: isStalled,
    ),
  );

  /// 歌词正在异步加载；不应复用音频准备状态阻塞播放器。
  bool isLoadingLyrics = false;
  bool addListeningTimeEnabled = true;
  AudioQuality audioQuality = AudioQuality.standard;
  AudioQuality get playbackQuality => _committedSource?.quality ?? audioQuality;

  /// 是否开启音质智能切换（播放失败时自动降级重试）。
  bool smartQualityEnabled = false;
  double playbackSpeed = 1.0;
  bool equalizerEnabled = false;
  List<int> equalizerLevels = List<int>.of(_defaultEqualizerLevels);
  String equalizerPresetName = '平直';
  EqualizerConfig equalizerConfig = EqualizerConfig.fallback(
    _defaultEqualizerLevels,
  );
  bool bassBoostEnabled = false;
  double bassBoostStrength = 0.45;
  bool audioInterruptionEnabled = true;
  bool autoResumeAfterInterruption = false;
  bool autoPlayOnDeviceConnected = true;
  bool desktopLyricsEnabled = false;
  LyricDisplayMode lyricDisplayMode = LyricDisplayMode.lyricsWithTranslation;
  DesktopLyricsSettings desktopLyricsSettings = const DesktopLyricsSettings();

  /// 音量均衡（LUFS 响度标准化）。
  bool volumeNormalizationEnabled = false;
  double volumeNormalizationRefLufs = -14.0;
  final VolumeNormalizationService _volNormService =
      VolumeNormalizationService();
  Timer? _autoResumeTimer;
  Duration? sleepTimerRemaining;
  final ValueNotifier<Duration?> sleepTimerRemainingListenable =
      ValueNotifier<Duration?>(null);
  final ValueNotifier<SleepTimerUiState> sleepTimerUiListenable =
      ValueNotifier<SleepTimerUiState>(const SleepTimerUiState());
  Timer? _sleepTimer;
  DateTime? _sleepTimerEnd;
  bool _sleepFinishCurrentSong = false;
  bool _sleepFinishCurrentSongOption = false;
  bool _sleepTimerSheetFinishSong = false;
  String? errorMessage;
  int seekRevision = 0;
  int? _androidAudioSessionId;
  int _volumeNormApplySerial = 0;
  Completer<void>? _startupSession;
  int? _bypassBoostGeneration;
  final _loudnessLookup = LoudnessLookup();
  final _hydratingLoudness = <String, Future<void>>{};

  /// The loudness window shares the transition coordinator's generation, so a
  /// committed entry and its pipeline generation can never drift apart.
  late final _playbackLoudness = PlaybackLoudness(
    generation: () => _transitions.generation,
  );
  AudioQuality? _normalizationQuality;
  bool _disposed = false;
  int _queueRevision = 0;
  Future<void>? _queueExpansionFuture;
  final Map<String, LyricCandidate> _manualLyricCandidates = {};
  int _lyricsLoadGeneration = 0;
  final _lyricMemory = <String, List<LyricLine>>{};
  final _lyricRequests = <String, Future<List<LyricLine>>>{};
  String? _metadataPrefetchKey;
  Song? _metadataPrevious;
  Song? _metadataCurrent;
  Song? _metadataNext;
  final _metadataQualities = <String, AudioQuality>{};
  Set<String> _retainedLyricKeys = {};
  Song? _shuffleNext;
  String? _shuffleContext;
  int _playRequestGeneration = 0;

  // ===== 加载状态机：intent → resolve → claim → replace → commit → play =====
  /// 每次点击 +1；只有最新的意图可以暂停、替换音源或提交。
  int _loadSerial = 0;
  String? _preparingSongKey;

  /// 正在解析/替换、尚未提交的歌曲 key；null 表示没有进行中的加载。
  String? get preparingSongKey => _preparingSongKey;

  /// 最新意图正在加载的歌曲 key（含来源），用于判断队列改动是否让加载失效。
  String? _pendingLoadSongKey;

  /// UI 判断某首歌是否正在加载（提交之前唯一的可见中间态）。
  bool isPreparingSong(Song song) =>
      _preparingSongKey != null && _preparingSongKey == _songKey(song);

  /// 最近一次成功提交的歌曲，用于替换失败后的回滚。
  Song? _lastCommittedSong;

  /// 高频位置更新只通知进度/歌词组件，不触发整个播放器树重建。
  final ValueNotifier<Duration> positionListenable = ValueNotifier<Duration>(
    Duration.zero,
  );

  // ===== 观测：进度推进代次与静默缓冲检测 =====
  /// 只在"位置真正前进"时递增。诊断事件（core/ao 状态、会话重建）**不会**
  /// 推进它，因此可以用它作废那些基于旧快照的 buffering 判定。
  int progressRevision = 0;

  /// 位置多久没有前进就判定为 stalled。低于一个 positionStream 刻度
  /// （最长 200ms）会让正常播放被误判。
  ///
  /// 已知边界：本看门狗只在 positionStream **有刻度**时求值。若流完全停止
  /// 发事件（长缓冲、设备丢失），stalled 不会触发——那种情况由
  /// [isBuffering] / 设备事件覆盖。
  static const stalledAfter = Duration(seconds: 5);
  Duration _lastProgressValue = Duration.zero;
  Duration? _lastProgressAt;
  bool isStalled = false;

  void _noteProgressTick(Duration value) {
    final now = _transitionClock.elapsed;
    if (value > _lastProgressValue) {
      _lastProgressValue = value;
      _lastProgressAt = now;
      if (isStalled) isStalled = false;
      progressRevision++;
      return;
    }
    // 第一个刻度只建立基线：位置可能一直停在 0（长前奏、纯静音开头），
    // 不能因为"没动过"就直接判 stalled。
    final since = _lastProgressAt;
    if (since == null) {
      _lastProgressAt = now;
      return;
    }
    if (isStalled || !isPlaying) return;
    if (now - since < stalledAfter) return;
    isStalled = true;
    _traceTransition('stalled', detail: 'positionMs=${value.inMilliseconds}');
    notifyListeners();
  }

  void _resetProgressWatch() {
    _lastProgressValue = Duration.zero;
    _lastProgressAt = null;
    isStalled = false;
  }

  LyricCandidate? manualLyricCandidateFor(Song song) =>
      _manualLyricCandidates[song.hash];

  /// 署名/水印隐藏，歌名/歌手标题卡保留展示；二者都保留在解析结果中
  /// 以维持翻译轨的原始行号对齐。
  static List<LyricLine> _visibleLyrics(List<LyricLine> lines) => lines
      .where((line) => !line.hidden || line.titleCard)
      .toList(growable: false);

  int get queueRevision => _queueRevision;

  Future<List<LyricCandidate>> searchLyricCandidates(Song song) =>
      _api.searchLyricCandidates(song);

  Future<List<LyricLine>> previewLyricCandidate(LyricCandidate candidate) =>
      _api.lyricsFromCandidate(candidate);

  Future<bool> selectLyricCandidate(
    Song song,
    LyricCandidate candidate, {
    List<LyricLine>? preview,
  }) async {
    // 手动选择优先于任何尚未返回的自动歌词请求。
    final requestGeneration = ++_lyricsLoadGeneration;
    final selected = preview ?? await _api.lyricsFromCandidate(candidate);
    if (requestGeneration != _lyricsLoadGeneration ||
        currentSong?.hash != song.hash) {
      return false;
    }
    if (selected.isEmpty) return false;
    _manualLyricCandidates[song.hash] = candidate;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _manualLyricCandidatesSettingKey,
      jsonEncode({
        for (final entry in _manualLyricCandidates.entries)
          entry.key: entry.value.toJson(),
      }),
    );
    if (requestGeneration == _lyricsLoadGeneration &&
        currentSong?.hash == song.hash) {
      lyrics = _visibleLyrics(selected);
      notifyListeners();
      _syncDesktopLyrics();
    }
    return true;
  }

  Future<void> restoreAutomaticLyrics(Song song) async {
    // 立即使正在进行的自动请求失效，避免它在偏好写入期间回填旧结果。
    ++_lyricsLoadGeneration;
    _manualLyricCandidates.remove(song.hash);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _manualLyricCandidatesSettingKey,
      jsonEncode({
        for (final entry in _manualLyricCandidates.entries)
          entry.key: entry.value.toJson(),
      }),
    );
    await loadLyrics(song, force: true);
  }

  Future<void> setLyricDisplayMode(LyricDisplayMode mode) async {
    lyricDisplayMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('settings.lyric_display_mode', mode.name);
    notifyListeners();
  }

  bool get isScrubbing => _isScrubbing;
  bool get isAudioEffectsSupported => _audioEffects.isAudioEffectsSupported;
  bool get isBassBoostSupported => _audioEffects.isBassBoostSupported;
  String get audioEffectsLabel {
    if (!isAudioEffectsSupported) {
      return '当前平台暂不支持';
    }
    if (equalizerEnabled) {
      return '均衡器：$equalizerPresetName';
    }
    if (bassBoostEnabled) {
      return 'Bass ${(bassBoostStrength * 100).round()}%';
    }
    return '关闭';
  }

  String get playbackSpeedLabel {
    if (playbackSpeed == playbackSpeed.roundToDouble()) {
      return '${playbackSpeed.round()}x';
    }
    return '${playbackSpeed}x';
  }

  Duration get smoothPosition {
    if (_isScrubbing) {
      return position;
    }
    if (!isPlaying ||
        isBuffering ||
        audioPlayer.processingState != ProcessingState.ready) {
      return position;
    }
    final value = position + _positionClock.elapsed * playbackSpeed;
    if (duration > Duration.zero && value > duration) {
      return duration;
    }
    return value;
  }

  int get currentIndex {
    final song = currentSong;
    if (song == null) {
      return -1;
    }
    if (_committedQueueIndex >= 0 &&
        _committedQueueIndex < queue.length &&
        identical(queue[_committedQueueIndex], song)) {
      return _committedQueueIndex;
    }
    final index = queue.indexWhere((item) => identical(item, song));
    return index >= 0
        ? index
        : queue.indexWhere(
            (item) => _metadataSongKey(item) == _metadataSongKey(song),
          );
  }

  int get activeLyricIndex {
    if (lyrics.isEmpty) {
      return -1;
    }
    final target = smoothPosition;
    var low = 0;
    var high = lyrics.length - 1;
    var result = 0;
    while (low <= high) {
      final middle = (low + high) >> 1;
      if (target >= lyrics[middle].time) {
        result = middle;
        low = middle + 1;
      } else {
        high = middle - 1;
      }
    }
    return result;
  }

  String get playbackModeLabel {
    return switch (playbackMode) {
      PlaybackMode.playlistLoop => '歌单循环',
      PlaybackMode.shuffle => '随机播放',
      PlaybackMode.singleLoop => '单曲循环',
    };
  }

  PlaybackMode cyclePlaybackMode() {
    playbackMode = switch (playbackMode) {
      PlaybackMode.playlistLoop => PlaybackMode.shuffle,
      PlaybackMode.shuffle => PlaybackMode.singleLoop,
      PlaybackMode.singleLoop => PlaybackMode.playlistLoop,
    };
    // 模式决定下一曲的选法，预选作废。
    _clearPreparedNext();
    _scheduleSessionPersist();
    notifyListeners();
    return playbackMode;
  }

  Future<void> setAddListeningTimeEnabled(bool enabled) async {
    if (addListeningTimeEnabled == enabled) {
      return;
    }
    addListeningTimeEnabled = enabled;
    final updateCloudSetting = cloudPlaybackSync?.setGradeEnabled(enabled);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_listenTimeSettingKey, enabled);
    notifyListeners();
    await updateCloudSetting;
  }

  Future<void> playCachedSong(PlayCacheEntry entry) async {
    await _playSong(
      entry.song,
      queue: [entry.song],
      quality: entry.quality,
      selectedCache: entry,
      ordinarySelection: true,
    );
    if (errorMessage != null) throw StateError(errorMessage!);
  }

  Future<void> playSong(Song song, {List<Song>? queue}) =>
      _playSong(song, queue: queue, ordinarySelection: true);

  /// 从下载页播放实际保留的音质，不修改用户默认音质，也不沿用网络队列。
  Future<void> playDownloadedSong(Song song) {
    final entry = downloadController?.entryFor(song);
    return _playSong(
      song,
      queue: [song],
      ordinarySelection: true,
      quality: entry?.status == DownloadStatus.downloaded
          ? entry!.quality
          : null,
    );
  }

  /// 只调整播放队列（增删改），保持当前条目与播放进度继续播放。
  ///
  /// 队列增删改必须用它；[playSong] 一律把点击当作从头播放这首歌。
  Future<void> updateQueueContext(List<Song> songs) async {
    final current = currentSong;
    if (isPersonalFmActive || current == null || songs.isEmpty) return;
    final next = List<Song>.of(songs);
    if (_indexInQueueIn(next, current) < 0) {
      next.insert(0, current);
    }
    queue = next;
    ++_queueRevision;
    _queueExpansionFuture = null;
    // 只换队列上下文：预解析与旧完成租约作废，但在途的播放意图继续。
    _clearPreparedNext();
    _cancelLoadIntentIfSongLeftQueue();
    _committedQueueIndex = _indexInQueueIn(next, current);
    await _audioHandler.setSongQueue(
      queueSongs: queue,
      queueIndex: currentIndex,
      currentSong: current,
    );
    _scheduleSessionPersist();
    notifyListeners();
  }

  /// 一次点击 = 一个带检查点的加载状态机：
  /// intent → resolve → claim → replace → commit → play。
  ///
  /// 暂停被推迟到 claim/replace，resolve 期间播放器继续播旧条目；进入
  /// replace 之后不再放弃，因此“被取代”只可能发生在不改变播放器状态的
  /// cp1/cp2。
  Future<void> _playSong(
    Song song, {
    List<Song>? queue,
    _PreparedNextSource? prepared,
    int? queueIndex,
    String reason = 'explicit_load',
    bool preserveProgress = false,
    AudioQuality? quality,
    PlayCacheEntry? selectedCache,
    PersonalFmSelection? fm,
    bool fmNatural = false,
    bool ordinarySelection = false,
    void Function(PlaybackFailure)? onFailure,
  }) async {
    _cancelAutomaticResume();
    _audioHandler.invalidatePendingPlay();
    // ── intent：作废旧意图，此刻绝不触碰播放器 ──
    final fmToLeave = ordinarySelection && isPersonalFmActive
        ? _fmSession
        : null;
    final requestedQueue = fmToLeave == null
        ? null
        : List<Song>.of(queue ?? [song]);
    if (selectedCache == null) prepared ??= _consumePreparedNext(song);
    _clearPreparedNext();
    final serial = ++_loadSerial;
    final generation = ++_playRequestGeneration;
    final intent = _transitions.beginIntent();
    final targetQuality = quality ?? audioQuality;
    ++_seekSerial;
    _isSeeking = false;
    _isScrubbing = false;
    _cancelPendingPlaybackCache();
    // 只有显式的“保持进度”请求续播；点击一首歌一律从头播放。
    final start = preserveProgress ? smoothPosition : Duration.zero;
    final resumePlayback = preserveProgress ? isPlaying : true;
    bool alive(String stage) {
      final ok =
          !_disposed &&
          (fm == null || _isValidFmPending(fm)) &&
          (!fmNatural || !_sleepFinishCurrentSong) &&
          serial == _loadSerial &&
          generation == _playRequestGeneration &&
          _transitions.isCurrentIntent(intent);
      if (!ok) {
        _traceTransition(
          'load_abandoned',
          detail: 'stage=$stage serial=$serial reason=$reason',
        );
      }
      return ok;
    }

    isPreparing = true;
    _preparingSongKey = _songKey(song);
    _pendingLoadSongKey = _metadataSongKey(song);
    errorMessage = null;
    if (fmToLeave == null && fm == null && queue != null && queue.isNotEmpty) {
      this.queue = List.of(queue);
      ++_queueRevision;
      _queueExpansionFuture = null;
    } else if (fm == null && this.queue.isEmpty) {
      this.queue = [song];
    }
    // 队列上下文按歌曲 key 定位：歌单刷新后同一首歌是新实例。
    final targetIndex = requestedQueue != null && requestedQueue.isNotEmpty
        ? _indexInQueueIn(requestedQueue, song)
        : preserveProgress
        ? (queueIndex ?? currentIndex)
        : (queueIndex ?? _indexInQueue(song));
    notifyListeners();
    playbackAttempts++;
    _traceTransition(
      'load_intent',
      detail:
          'serial=$serial reason=$reason quality=${targetQuality.apiValue} '
          'queueIndex=$targetIndex',
    );
    final stageWatch = Stopwatch()..start();
    try {
      // ── resolve + claim + replace：过期意图在动播放器之前就退出 ──
      final qualities = <AudioQuality>[targetQuality];
      if (smartQualityEnabled) {
        var lower = _nextLowerQuality(targetQuality);
        while (lower != null) {
          qualities.add(lower);
          lower = _nextLowerQuality(lower);
        }
      }
      final hasLocalIndex =
          downloadController != null && song.source != SongSource.local;
      if (hasLocalIndex) {
        try {
          await downloadController!.initialize();
        } catch (_) {
          // An unreadable index must not block direct playback.
        }
        if (!alive('local_index')) return;
      }
      final status = selectedCache == null && hasLocalIndex
          ? await networkStatus()
          : NetworkStatus.online;
      final offline = status == NetworkStatus.offline;
      if (!alive('connectivity')) return;
      final plans = <({AudioQuality quality, bool prepared, bool localOnly})>[
        if (hasLocalIndex || selectedCache != null)
          (quality: targetQuality, prepared: false, localOnly: true),
        if (selectedCache == null) ...[
          if (prepared != null &&
              (prepared.isLocal || status == NetworkStatus.online))
            (quality: targetQuality, prepared: true, localOnly: false),
          if (status == NetworkStatus.online)
            (quality: targetQuality, prepared: false, localOnly: false),
          if (hasLocalIndex)
            for (final item in AudioQuality.values.reversed)
              if (item != targetQuality)
                (quality: item, prepared: false, localOnly: true),
          // Captive portals and blocked validation probes can look alike.
          // Try all local copies first, but still allow an accessible origin.
          if (status == NetworkStatus.unverified)
            (quality: targetQuality, prepared: false, localOnly: false),
          if (!offline)
            for (final item in qualities.skip(1))
              (quality: item, prepared: false, localOnly: false),
        ],
      ];
      Object? lastError;
      var onlyEmptySources = true;
      final failedPaths = <String>{};
      var replaced = false;
      _ResolvedSource? resolved;
      for (var i = 0; i < plans.length; i++) {
        final plan = plans[i];
        if (!alive('resolve')) return;
        try {
          resolved = await _resolveSource(
            song,
            prepared: plan.prepared ? prepared : null,
            quality: plan.quality,
            localOnly: plan.localOnly,
            selectedCache: selectedCache,
            alive: alive,
          );
          if (resolved == null || failedPaths.contains(resolved.url)) continue;
        } catch (error) {
          if (error is _LoadSuperseded) return;
          lastError = error;
          onlyEmptySources &=
              _classifyLoadFailure(error) == PlaybackFailure.resolveEmpty;
          _traceTransition(
            'load_resolve_failed',
            detail:
                'serial=$serial quality=${plan.quality.apiValue} '
                'elapsedMs=${stageWatch.elapsedMilliseconds}',
          );
          continue;
        }
        // cp1/cp2：确认自己仍是最新意图后才允许暂停。
        if (!alive('cp1')) return;
        if (!alive('cp2')) return;
        _traceTransition(
          'load_claim',
          detail:
              'serial=$serial quality=${resolved.quality.apiValue} '
              'local=${resolved.isLocal} '
              'elapsedMs=${stageWatch.elapsedMilliseconds}',
        );
        // ── replace：暂停与替换原子完成，进入临界区后不再放弃 ──
        try {
          // 与解码器加载并行补取旧缓存缺失的响度，绝不等待网络。
          if (resolved.isLocal &&
              status == NetworkStatus.online &&
              selectedCache == null &&
              resolved.loudness?.canNormalize != true &&
              volumeNormalizationEnabled) {
            _retainMetadataWindow(
              loadingKey: _loudnessKey(song, resolved.quality),
            );
            _restoreLocalLoudness(song, resolved.quality, resolved.loudness);
          }
          await _replaceCommittedSource(
            song,
            resolved,
            queueIndex: targetIndex,
            start: start,
            serial: serial,
            queueOverride: fm == null ? requestedQueue : [song],
            canReplace: () => alive('before_replace'),
            beforeReplace: () {
              _replacementCheckpoint ??= (
                position: _fmCompleted ? duration : position,
                playing:
                    audioPlayer.playing &&
                    !_fmCompleted &&
                    audioPlayer.processingState != ProcessingState.completed,
                entry: currentEntryId,
              );
            },
          );
          replaced = true;
          break;
        } catch (error) {
          if (error is _LoadSuperseded) return;
          lastError = error;
          onlyEmptySources = false;
          _traceTransition(
            'load_replace_failed',
            detail:
                'serial=$serial elapsedMs=${stageWatch.elapsedMilliseconds}',
          );
          // 纯本地文件没有网络回退：直接失败回滚，不再重试。
          if (song.source == SongSource.local) break;
          if (resolved.isLocal) {
            // Only discard the failed path. The other copy may still be valid.
            if (!alive('invalidate_local')) return;
            try {
              await downloadController?.invalidateLocalSource(
                song,
                resolved.quality,
                path: resolved.url,
              );
            } catch (error) {
              // A denied MediaStore deletion must not block the other copy.
              debugPrint('[KA Music][cache] cleanup failed: $error');
            }
            failedPaths.add(resolved.url);
            if (plan.localOnly && selectedCache == null) {
              plans.insert(i + 1, plan);
            }
          }
          if (!alive('replace_retry')) return;
        }
      }
      final committed = resolved;
      if (!replaced || committed == null) {
        if (!alive('failure')) return;
        _traceTransition(
          'load_fail',
          detail:
              'serial=$serial reason=$reason quality=${targetQuality.apiValue} '
              'elapsedMs=${stageWatch.elapsedMilliseconds} error=$lastError',
        );
        final failure = _classifyLoadFailure(lastError);
        errorMessage = selectedCache != null
            ? '所选缓存不可用'
            : offline
            ? '当前无网络，未找到可播放的本地文件'
            : playbackFailureMessage(failure);
        _traceTransition(
          'load_fail_classified',
          detail: 'failure=${failure.name}',
        );
        onFailure?.call(
          failure == PlaybackFailure.resolveEmpty && !onlyEmptySources
              ? PlaybackFailure.unknown
              : failure,
        );
        await _recoverPreviousEntry(
          serial: serial,
          canRestore: () => alive('recover'),
        );
        return;
      }
      // cp3：替换已经发生，即使被取代也必须清干净加载态（finally 负责），
      // 但不能提交——展示与状态只属于最新意图。
      if (!alive('cp3')) return;
      // ── commit：展示、歌词、通知栏、响度代次与历史一次性提交 ──
      // 解析期间队列可能已被刷新：提交时以当前队列重新定位。
      if (requestedQueue != null) {
        this.queue = requestedQueue.isEmpty ? [song] : requestedQueue;
        ++_queueRevision;
        _queueExpansionFuture = null;
      }
      _committedQueueIndex =
          targetIndex >= 0 &&
              targetIndex < this.queue.length &&
              identical(this.queue[targetIndex], song)
          ? targetIndex
          : _indexInQueue(song);
      if (fmToLeave != null && identical(fmToLeave, _fmSession)) {
        _departFmTrack(fmToLeave, finalDeparture: true);
        _clearPersonalFm(finishFeedback: true);
      }
      _committedSource = committed;
      _commitPlayback(
        song,
        committed.quality,
        committed.loudness,
        reason: reason,
        start: start,
        fm: fm,
        fmNatural: fmNatural,
      );
      _replacementCheckpoint = null;
      downloadController?.setActivePlaybackPath(
        committed.isLocal ? committed.url : null,
      );
      _committedLocalPath = committed.isLocal ? committed.url : null;
      await _prepareStartupGain('transition');
      // commit 会使原 intent 失效。等待设备确认期间仍须尊重暂停和切歌。
      if (_disposed ||
          serial != _loadSerial ||
          generation != _playRequestGeneration) {
        return;
      }
      isPreparing = false;
      _preparingSongKey = null;
      notifyListeners();
      if (resumePlayback) {
        // ── play：播放请求失败不改动已提交条目，只给出可见错误 ──
        _traceTransition('play_requested', detail: 'serial=$serial');
        unawaited(
          _audioHandler.play().catchError((Object error, StackTrace stack) {
            if (_disposed || serial != _loadSerial) return;
            errorMessage = '播放失败，请重试';
            notifyListeners();
          }),
        );
        if (fm != null) _replenishPersonalFm();
      }
      final networkUrl = committed.networkUrl;
      if (networkUrl != null) {
        _schedulePlaybackCache(
          song,
          committed.quality,
          networkUrl,
          loudness: committed.loudness,
        );
      }
    } catch (error) {
      if (!alive('failure')) return;
      _traceTransition('load_fail', detail: 'serial=$serial unhandled=$error');
      errorMessage = '播放失败，请重试';
    } finally {
      if (serial == _loadSerial &&
          _replacementCheckpoint != null &&
          !_disposed) {
        await _recoverPreviousEntry(
          serial: serial,
          canRestore: () => !_disposed && serial == _loadSerial,
          resume: generation == _playRequestGeneration,
        );
      }
      // 清加载态只属于最新意图；被取代的意图把清理交给取代它的那次加载。
      if (serial == _loadSerial && !_disposed) {
        isPreparing = false;
        _preparingSongKey = null;
        _pendingLoadSongKey = null;
        if (_fmCompleted && generation == _playRequestGeneration) {
          if (_sleepFinishCurrentSong) {
            await _finishSleepAtBoundary();
          } else if (!fmNatural && _fmSession != null) {
            _departFmTrack(_fmSession!);
            if (audioPlayer.playing) unawaited(_audioHandler.pause());
          }
        }
        notifyListeners();
      }
    }
  }

  void _commitPlayback(
    Song song,
    AudioQuality quality,
    LoudnessData? loudness, {
    required String reason,
    Duration start = Duration.zero,
    PersonalFmSelection? fm,
    bool fmNatural = false,
  }) {
    _transitions.commit(_playlistLoadRevision);
    // 错误恢复的「同一首歌只自动恢复一次」标记：仅在播放实例换成**别的**
    // 歌曲时清除。恢复本身会重载同一首歌，标记必须保留，否则
    // 「重载 → 仍失败 → 再恢复」会变成死循环；而用户切到别的歌后再回来，
    // 应当重新获得一次自动恢复机会。
    if (_recoveringErrorFor != null && _recoveringErrorFor != _songKey(song)) {
      _recoveringErrorFor = null;
    }
    currentSong = song;
    _lastCommittedSong = song;
    // FM 的候选消耗与离曲反馈只在这里发生：提交之前一律不消耗候选。
    if (fm != null) _commitFmTrack(fm, natural: fmNatural);
    _selectNormalizationSource(song, quality, force: true);
    _rememberLoudness(song, quality, loudness);
    lyrics = const [];
    isLoadingLyrics = false;
    ++_lyricsLoadGeneration;
    _lastDesktopLyricIndex = -1;
    final event = audioPlayer.playbackEvent;
    _lastMediaEventTime = event.updateTime;
    duration = _mediaDuration(event, song.duration ?? Duration.zero);
    final advancing =
        audioPlayer.playing && event.processingState == ProcessingState.ready;
    _setPositionBase(
      advancing ? audioPlayer.position : start,
      playing: advancing,
    );
    _resetProgressWatch();
    _audioHandler.setCurrentMediaItem(song);
    if (isPersonalFmActive) {
      _syncPersonalFmQueue();
      if (fmNatural && !isPreparing) _replenishPersonalFm();
    } else {
      unawaited(
        _audioHandler.setSongQueue(queueSongs: queue, queueIndex: currentIndex),
      );
    }
    // 回滚（reason=recover）是对上一条目的恢复，不是本次请求的成功，
    // 计入成功率会把失败请求洗成成功。
    if (reason == 'recover') {
      recoverCommits++;
    } else {
      playbackCommits++;
    }
    // 两种自动续播都算：显式重载（native_completed）与原生边界交接
    // （native_auto_advance）。否则「自动续播成功率」会在无缝播放开启后
    // 把成功的交接算成失败。
    if (reason == 'native_completed' || reason == 'native_auto_advance') {
      autoAdvanceCommits++;
    }
    _traceTransition(
      'committed',
      detail:
          'serial=$_loadSerial reason=$reason '
          'startMs=${start.inMilliseconds} '
          'positionOwner=$currentEntryId durationOwner=$currentEntryId',
    );
    unawaited(loadLyrics(song));
    unawaited(_syncDesktopLyricsVisibility());
    if (reason != 'recover') {
      unawaited(_historyService.record(song));
      _beginListeningSession(song);
    }
    _scheduleSessionPersist();
  }

  /// 队列内定位：歌单刷新后同一首歌可能是新实例，按 key 匹配而非对象同一性。
  int _indexInQueueIn(List<Song> songs, Song song) {
    final key = _metadataSongKey(song);
    return songs.indexWhere((item) => _metadataSongKey(item) == key);
  }

  int _indexInQueue(Song song) => _indexInQueueIn(queue, song);

  /// resolve 阶段：只解析播放地址与响度，绝不触碰播放器。
  ///
  /// 本地音源优先，其次预解析地址，最后走网络（含音质梯度）。
  /// 任何一次网络往返前后都检查意图，过期即抛 [_LoadSuperseded]。
  Future<_ResolvedSource?> _resolveSource(
    Song song, {
    _PreparedNextSource? prepared,
    required AudioQuality quality,
    required bool Function(String) alive,
    required bool localOnly,
    PlayCacheEntry? selectedCache,
  }) async {
    void checkStage() {
      if (!alive('resolve')) throw const _LoadSuperseded();
    }

    if (localOnly) {
      final local = selectedCache == null
          ? downloadController?.localSourceFor(song, quality)
          : downloadController?.cachedSourceFor(song, quality);
      if (selectedCache != null && local?.path != selectedCache.filePath) {
        throw StateError('缓存文件已失效');
      }
      if (local != null) {
        checkStage();
        _loudnessLookup.put(_loudnessKey(song, quality), local.loudness);
        return _ResolvedSource(
          url: local.path,
          quality: quality,
          loudness: local.loudness,
          isLocal: true,
        );
      }
    }
    if (localOnly) return null;
    if (song.source == SongSource.local) {
      checkStage();
      return _ResolvedSource(url: song.id, quality: quality, isLocal: true);
    }
    if (prepared != null) {
      checkStage();
      _loudnessLookup.put(
        _loudnessKey(song, prepared.quality),
        prepared.loudness,
      );
      return _ResolvedSource(
        url: prepared.url,
        quality: prepared.quality,
        loudness: prepared.loudness,
        // 本地候选不得当作网络地址：否则提交后会再次进入播放缓存，
        // 把本地文件路径交给下载器。
        networkUrl: prepared.isLocal ? null : prepared.url,
        isLocal: prepared.isLocal,
      );
    }
    checkStage();
    final PlayUrl playUrl = song.isCloudDrive
        ? await _api.cloudSongUrl(song)
        : await _api.songUrl(song, quality: quality);
    checkStage();
    if (playUrl.url.isEmpty) {
      throw Exception(
        song.isCloudDrive ? '云盘歌曲暂时没有可播放地址' : '${quality.badge} 暂时没有可播放地址',
      );
    }
    _loudnessLookup.put(_loudnessKey(song, quality), playUrl.loudness);
    return _ResolvedSource(
      url: playUrl.url,
      quality: quality,
      loudness: playUrl.loudness,
      networkUrl: playUrl.url,
    );
  }

  /// replace 阶段：暂停旧条目并替换音源，两者之间没有业务逻辑，
  /// 因此不存在“已暂停但没有新条目”的可被取代窗口。
  ///
  /// 原生加载在 [_sourceLoadChain] 上串行，多个意图不会交叉替换音源。
  Future<void> _replaceCommittedSource(
    Song song,
    _ResolvedSource resolved, {
    required int queueIndex,
    required Duration start,
    required int serial,
    List<Song>? queueOverride,
    bool Function()? canReplace,
    VoidCallback? beforeReplace,
  }) {
    final queueSnapshot = queueOverride ?? List<Song>.of(queue);
    final index = queueIndex >= 0 && queueIndex < queueSnapshot.length
        ? queueIndex
        : 0;
    _traceTransition(
      'load_replace',
      detail:
          'serial=$serial index=$index startMs=${start.inMilliseconds} '
          'local=${resolved.isLocal}',
    );
    final operation = _sourceLoadChain.then((_) async {
      if (_disposed || canReplace?.call() == false) {
        throw const _LoadSuperseded();
      }
      beforeReplace?.call();
      _loadStartAtUs = _transitionClock.elapsedMicroseconds;
      ++_playlistLoadRevision;
      _activePlaylistSource = null;
      await _audioHandler.loadSong(
        song: song,
        url: resolved.url,
        queueSongs: queueSnapshot,
        queueIndex: index,
        start: start,
        loadSerial: serial,
      );
      if (_disposed) {
        throw StateError('Superseded playback load');
      }
      final state = audioPlayer.sequenceState;
      if (state.sequence.length != 1 || state.currentSource?.tag != song) {
        throw StateError('Single-source load not acknowledged');
      }
      _activePlaylistSource = state.currentSource;
    });
    _sourceLoadChain = operation.catchError(
      (Object error, StackTrace stack) {},
    );
    return operation;
  }

  /// 进入临界区之后失败：重新加载上一有效条目并恢复进度，
  /// 而不是把播放器留在“已暂停、无提交”的状态。
  Future<void> _recoverPreviousEntry({
    required int serial,
    required bool Function() canRestore,
    bool resume = true,
  }) async {
    final checkpoint = _replacementCheckpoint;
    if (checkpoint == null || !canRestore()) return;
    bool ownsCheckpoint() =>
        canRestore() &&
        identical(checkpoint, _replacementCheckpoint) &&
        checkpoint.entry == currentEntryId;

    final previous = _lastCommittedSong;
    final source = _committedSource;
    final restoreProgress = checkpoint.position;
    try {
      if (previous == null || source == null) {
        if (ownsCheckpoint()) await _audioHandler.stop();
        return;
      }
      await _replaceCommittedSource(
        previous,
        source,
        queueIndex: currentIndex,
        start: restoreProgress,
        serial: serial,
        canReplace: ownsCheckpoint,
      );
      if (!ownsCheckpoint()) return;
      _commitPlayback(
        previous,
        source.quality,
        source.loudness,
        reason: 'recover',
        start: restoreProgress,
      );
      _traceTransition(
        'load_recovered',
        detail: 'positionMs=${restoreProgress.inMilliseconds}',
      );
      final recoveryGeneration = _playRequestGeneration;
      await _prepareStartupGain('recover');
      if (resume &&
          checkpoint.playing &&
          !_disposed &&
          serial == _loadSerial &&
          recoveryGeneration == _playRequestGeneration) {
        unawaited(
          _audioHandler.play().catchError((Object error, StackTrace stack) {}),
        );
      }
    } on _LoadSuperseded {
      return;
    } catch (error) {
      if (!ownsCheckpoint()) return;
      _traceTransition('load_recover_failed', detail: 'error=$error');
      errorMessage = '播放失败，请重试';
    } finally {
      if (serial == _loadSerial &&
          identical(checkpoint, _replacementCheckpoint)) {
        _replacementCheckpoint = null;
      }
    }
  }

  String _metadataSongKey(Song song) => '${song.source.name}:${_songKey(song)}';

  void _retainMetadataWindow({String? loadingKey}) {
    final songs = <Song>[?_metadataPrevious, ?_metadataCurrent, ?_metadataNext];
    final identities = songs.map(_metadataSongKey).toSet();
    _metadataQualities.removeWhere((key, _) => !identities.contains(key));
    _retainedLyricKeys = songs.map(_lyricKey).toSet();
    _lyricMemory.removeWhere((key, _) => !_retainedLyricKeys.contains(key));
    _loudnessLookup.retainKeys({
      ?loadingKey,
      ...songs.map(
        (song) => _loudnessKey(
          song,
          _metadataQualities[_metadataSongKey(song)] ?? audioQuality,
        ),
      ),
    });
  }

  String _loudnessKey(Song song, AudioQuality quality) =>
      '${song.source.name}:${_songKey(song)}:${quality.apiValue}';

  void _selectNormalizationSource(
    Song song,
    AudioQuality quality, {
    bool force = false,
  }) {
    if (_metadataCurrent == null ||
        _metadataSongKey(_metadataCurrent!) != _metadataSongKey(song)) {
      _metadataPrevious = _metadataCurrent;
      _metadataCurrent = song;
      _metadataNext = null;
    }
    _metadataQualities[_metadataSongKey(song)] = quality;
    _retainMetadataWindow();
    final key = _loudnessKey(song, quality);
    if (!force && _playbackLoudness.key == key) return;
    ++_volumeNormApplySerial;
    _volNormService.invalidatePending();
    _normalizationQuality = quality;
    _playbackLoudness.begin(key, _loudnessLookup.get(key));
    debugPrint(
      '[KA Music][volume-norm] source key=$key generation=${_playbackLoudness.generation}',
    );
  }

  void _rememberLoudness(Song song, AudioQuality quality, LoudnessData? data) {
    final key = _loudnessKey(song, quality);
    _loudnessLookup.put(key, data);
    _playbackLoudness.accept(key, _playbackLoudness.generation, data);
  }

  void _restoreLocalLoudness(
    Song song,
    AudioQuality quality,
    LoudnessData? loudness,
  ) {
    final key = _loudnessKey(song, quality);
    final available = loudness?.canNormalize == true
        ? loudness
        : _loudnessLookup.get(key);
    if (available != null) {
      _rememberLoudness(song, quality, available);
      return;
    }
    // The server already answered "no loudness for this song": asking again
    // would be a fresh network round trip for a value that cannot change.
    if (_loudnessLookup.isKnownUnnormalizable(key)) return;
    if (volumeNormalizationEnabled) {
      unawaited(_hydrateLocalLoudness(song, quality));
    }
  }

  Future<void> _hydrateLocalLoudness(Song song, AudioQuality quality) {
    // Loudness is per-song metadata, NOT per playback pipeline generation:
    // keying the dedup map by generation made every reload re-request the same
    // song. The key now matches LoudnessLookup's own key space.
    final key = _loudnessKey(song, quality);
    return _hydratingLoudness.putIfAbsent(
      key,
      () => _hydrateLocalLoudnessOnce(song, quality).whenComplete(() {
        _hydratingLoudness.remove(key);
      }),
    );
  }

  Future<void> _hydrateLocalLoudnessOnce(
    Song song,
    AudioQuality quality,
  ) async {
    if (song.source == SongSource.local) {
      return;
    }
    final key = _loudnessKey(song, quality);
    final generation = _playbackLoudness.generation;
    try {
      final loudness = await _loudnessLookup.resolve(key, () async {
        final playUrl = song.isCloudDrive
            ? await _api.cloudSongUrl(song)
            : await _api.songUrl(song, quality: quality);
        return playUrl.loudness;
      });
      if (loudness == null || _disposed) return;
      if (_playbackLoudness.accept(key, generation, loudness)) {
        unawaited(_applyVolumeNormalization(reason: 'metadata'));
      } else {
        debugPrint('[KA Music][volume-norm] metadata cached for later: $key');
      }
      // Persist independently: slow storage must never delay gain application.
      await downloadController?.updateLocalLoudness(song, quality, loudness);
    } catch (error) {
      debugPrint(
        '[KA Music][volume-norm] loudness lookup/persist failed: $error',
      );
    }
  }

  // 旧的 _loadNetworkSourceWithFallback/_loadAudioSource 已被
  // resolve + replace 两个阶段取代：解析不再触碰播放器，替换不再可被取代。

  /// 把一次失败映射到已存在的恢复动作。仅分类，不改变控制流。
  PlaybackFailure _classifyLoadFailure(Object? error) {
    if (error == null) return PlaybackFailure.unknown;
    if (error is _LoadSuperseded) return PlaybackFailure.unknown;
    final message = error.toString();
    if (message.contains('没有可播放地址')) return PlaybackFailure.resolveEmpty;
    if (error is StateError && message.contains('Single-source load')) {
      return PlaybackFailure.loadRejected;
    }
    if (message.contains('SocketException') ||
        message.contains('TimeoutException') ||
        message.contains('HttpException') ||
        message.contains('DioException')) {
      return PlaybackFailure.resolveNetwork;
    }
    return PlaybackFailure.unknown;
  }

  /// 返回更低一档的音质；已是最低档时返回 null。
  AudioQuality? _nextLowerQuality(AudioQuality quality) {
    switch (quality) {
      case AudioQuality.lossless:
        return AudioQuality.high;
      case AudioQuality.high:
        return AudioQuality.standard;
      case AudioQuality.standard:
        return null;
    }
  }

  Future<bool> addToQueue(Song song) async {
    if (isPersonalFmActive) return _insertPersonalFmSong(song, next: true);

    final songKey = song.hash.isNotEmpty ? song.hash : song.id;
    final currentSongKey = currentSong == null
        ? ''
        : (currentSong!.hash.isNotEmpty ? currentSong!.hash : currentSong!.id);
    if (songKey.isNotEmpty && songKey == currentSongKey) {
      return false;
    }

    final nextQueue = List<Song>.of(queue);
    final existingIndex = nextQueue.indexWhere((item) {
      final itemKey = item.hash.isNotEmpty ? item.hash : item.id;
      return itemKey.isNotEmpty && itemKey == songKey;
    });
    if (existingIndex >= 0) {
      nextQueue.removeAt(existingIndex);
    }

    if (nextQueue.isEmpty) {
      nextQueue.add(song);
    } else {
      final index = currentIndex;
      final insertIndex = index < 0
          ? 0
          : (index + 1).clamp(0, nextQueue.length);
      nextQueue.insert(insertIndex, song);
    }

    queue = nextQueue;
    ++_queueRevision;
    // 插播改变了"下一曲"，预选与旧完成租约作废；在途的播放意图不受影响。
    _clearPreparedNext();
    _cancelLoadIntentIfSongLeftQueue();
    await _audioHandler.setSongQueue(
      queueSongs: queue,
      queueIndex: currentIndex,
      currentSong: currentSong,
    );
    notifyListeners();
    return true;
  }

  Future<bool> replaceQueue(List<Song> songs, {int? expectedRevision}) async {
    if (isPersonalFmActive) return false;
    if (expectedRevision != null && expectedRevision != _queueRevision) {
      return false;
    }
    if (songs.isEmpty) return false;
    final current = currentSong;
    final currentKey = current == null ? '' : _songKey(current);
    final updated = <Song>[];
    final seen = <String>{};
    for (final song in songs) {
      final key = _songKey(song);
      if (key.isNotEmpty && seen.add(key)) updated.add(song);
    }
    if (updated.isEmpty) return false;
    queue = updated;
    ++_queueRevision;
    // 队列被替换，预选的下一曲可能已不在队列中；在途的播放意图只在其
    // 目标歌曲离开队列时才作废（歌单页后台补拉整张歌单不得吞掉点击）。
    _clearPreparedNext();
    _cancelLoadIntentIfSongLeftQueue();
    if (current != null &&
        currentKey.isNotEmpty &&
        !queue.any((song) => _songKey(song) == currentKey)) {
      queue.insert(0, current);
    }
    await _audioHandler.replaceSongQueue(
      queueSongs: queue,
      queueIndex: currentIndex,
      currentSong: current,
    );
    notifyListeners();
    return true;
  }

  void registerQueueExpansion(Future<void> future, int expectedRevision) {
    if (expectedRevision != _queueRevision) return;
    _queueExpansionFuture = future;
    unawaited(
      future.then<void>(
        (_) {
          if (_disposed || !identical(_queueExpansionFuture, future)) return;
          _queueExpansionFuture = null;
          _clearPreparedNext();
        },
        onError: (Object error, StackTrace stack) {
          if (identical(_queueExpansionFuture, future)) {
            _queueExpansionFuture = null;
          }
        },
      ),
    );
  }

  void _schedulePlaybackCache(
    Song song,
    AudioQuality quality,
    String url, {
    LoudnessData? loudness,
  }) {
    _cancelPendingPlaybackCache();
    _pendingPlayCacheSong = song;
    _pendingPlayCacheQuality = quality;
    _pendingPlayCacheUrl = url;
    _pendingPlayCacheLoudness = loudness;
    if (isPlaying && audioPlayer.processingState == ProcessingState.ready) {
      _resumePendingPlaybackCache();
    }
  }

  // Once admitted, the download belongs to DownloadController. A subsequent
  // pause or skip only affects the still-pending listening threshold.
  final _cacheListening = Stopwatch();

  void _cancelPendingPlaybackCache() {
    _pausePendingPlaybackCache();
    _cacheListening.reset();
    _pendingPlayCacheSong = null;
    _pendingPlayCacheQuality = null;
    _pendingPlayCacheUrl = null;
    _pendingPlayCacheLoudness = null;
  }

  void _pausePendingPlaybackCache() {
    _cacheListening.stop();
    _playCacheDelayTimer?.cancel();
    _playCacheDelayTimer = null;
  }

  void _resumePendingPlaybackCache() {
    if (_playCacheDelayTimer != null) return;
    final song = _pendingPlayCacheSong;
    final quality = _pendingPlayCacheQuality;
    final url = _pendingPlayCacheUrl;
    final loudness = _pendingPlayCacheLoudness;
    if (song == null || quality == null || url == null) return;
    if (currentSong?.hash != song.hash) return;
    _cacheListening.start();
    _playCacheDelayTimer = Timer(
      const Duration(seconds: 30) - _cacheListening.elapsed,
      () {
        _cancelPendingPlaybackCache();
        if (!isPlaying || currentSong?.hash != song.hash) return;
        final source = _activePlaylistSource;
        unawaited(
          downloadController?.cacheForPlayback(
            song,
            quality,
            url,
            loudness: loudness,
            capture:
                source is SharedPlaybackSource &&
                    source.uri == Uri.tryParse(url)
                ? source
                : null,
          ),
        );
      },
    );
  }

  String _songKey(Song song) => song.hash.isNotEmpty ? song.hash : song.id;

  // ===== 预加载歌曲 =====

  void _invalidateNavigation() {
    ++_playRequestGeneration;
    _transitions.invalidateWork();
    _transitions.invalidateIntents();
    _audioHandler.invalidatePendingPlay();
    isPreparing = false;
    _preparingSongKey = null;
    // seek / 换音质会作废当前导航：已追加的第二子源必须撤销。
    // just_audio 在 seek 期间会丢弃**所有**位置不连续事件（含真实过界），
    // 保留武装只会留下一个永远不会被认领、也永远不会被摘除的子源。
    if (_armedNext != null) {
      unawaited(_dropArmedNext());
    }
  }

  /// 队列被显式改动后只作废"目标歌曲已不在队列中"的在途意图：
  /// 歌单页后台补拉整张歌单（replaceQueue）不得吞掉用户的点击。
  void _cancelLoadIntentIfSongLeftQueue() {
    final key = _pendingLoadSongKey;
    if (key == null) return;
    if (queue.any((song) => _metadataSongKey(song) == key)) return;
    _transitions.invalidateIntents();
  }

  void _clearPreparedNext() {
    _prepareNextSerial++;
    _metadataPrefetchKey = null;
    _metadataNext = null;
    _retainMetadataWindow();
    _shuffleNext = null;
    _shuffleContext = null;
    _preparingNextSource = false;
    _preparedNext = null;
    _transitions.invalidateWork();
    // 只清理已过期的冷却条目：失败冷却按下一曲 key 记录，不得被本方法
    // （切模式/刷新队列/换音质/关开关等无关操作都会调用它）整体清空，
    // 否则下一个刻度会立刻重试同一首已确认失败的曲目。
    _pruneExpiredPrepareCooldowns();
    // 预解析候选作废时，已追加的原生子源必须一并撤销，否则会残留第二
    // 子源（切模式/换队列/换音质/手动切歌等路径都会走到这里）。
    // 幂等且带长度守卫，因此即使与随后的 setAudioSources 竞争也安全。
    if (_armedNext != null) {
      unawaited(_dropArmedNext());
    }
  }

  /// 丢弃已过期的冷却条目，避免 map 随播放过的曲目无界增长。
  void _pruneExpiredPrepareCooldowns() {
    final now = _transitionClock.elapsed;
    if (_prepareNextCooldownUntil.isNotEmpty) {
      _prepareNextCooldownUntil.removeWhere((_, until) => now >= until);
    }
    if (_armNextCooldownUntil.isNotEmpty) {
      _armNextCooldownUntil.removeWhere((_, until) => now >= until);
    }
  }

  // In stable mode structure is diagnostic data, NEVER a media transition.
  // Existing multi-child lists are rebuilt only at an explicit load boundary.
  Future<void> _onPlaylistSequenceChanged(SequenceState state) async {
    if (_disposed) return;
    // 子源泄漏是这套机制最危险的失效：长度只允许是 1 或 2（武装窗口）。
    // 单独打一条显眼日志，便于实机长稳测试直接 grep。
    if (state.sequence.length > 2) {
      debugPrint(
        '[KA Music][gapless] SUBSOURCE_LEAK length=${state.sequence.length} '
        'armed=${_armedNext?.songKey} index=${state.currentIndex}',
      );
    }
    _traceTransition(
      'playlist_structure_changed',
      detail:
          'children=${state.sequence.length} index=${state.currentIndex} '
          'sourceIds=${state.sequence.map(identityHashCode).join(",")}',
    );
  }

  bool get _ownsLoadedSource {
    final sequence = audioPlayer.sequenceState;
    return _activePlaylistSource != null &&
        sequence.sequence.length == 1 &&
        identical(sequence.currentSource, _activePlaylistSource);
  }

  /// 原生音源是否仍属于已提交条目。替换之后被取代的加载会把原生音源
  /// 换成尚未提交的条目，此时必须先走完整加载再播放。
  bool get _nativeSourceIsCommitted {
    final song = currentSong;
    return song != null &&
        _activePlaylistSource != null &&
        identical(_activePlaylistSource!.tag, song);
  }

  void _traceTransition(String event, {String detail = ''}) {
    // 跨事件耗时：把"从原生播完到重新出声"变成可回归的数字。
    // 单看 monoUs 只能证明"发生过"，证明不了"多快"。
    final now = _transitionClock.elapsedMicroseconds;
    final sinceCompleted = _lastCompletedAtUs == null
        ? ''
        : ' sinceCompletedUs=${now - _lastCompletedAtUs!}';
    final sinceLoadStart = _loadStartAtUs == null
        ? ''
        : ' sinceLoadStartUs=${now - _loadStartAtUs!}';
    if (event == 'native_completed') {
      _lastCompletedAtUs = now;
      _completedSerial = _loadSerial;
    }
    debugPrint(
      '[KA Music][transition] event=$event entry=$currentEntryId '
      'serial=$_loadSerial quality=${audioQuality.apiValue} '
      'candidate=${_preparedNext?.songKey} owner=${_preparedNext?.ownerEntryId} '
      'armed=${_armedNext?.songKey} '
      'queue=$_queueRevision load=$_playlistLoadRevision seek=${_transitions.seekRevision} '
      'request=${_transitions.requestRevision} generation=${_transitions.generation} '
      'progressRevision=$progressRevision '
      'monoUs=$now$sinceCompleted$sinceLoadStart $detail',
    );
  }

  /// 最近一次 native_completed 的单调时间戳；null 表示本轮还没有播完过。
  int? _lastCompletedAtUs;

  /// 该完成事件属于哪一次加载；自动续播聚合用它排除"完成后用户立刻手动切歌"。
  int? get completedSerial => _completedSerial;
  int? _completedSerial;

  /// 最近一次进入 replace 阶段的单调时间戳。
  int? _loadStartAtUs;

  /// 播放成功率计数器：按加载序列去重，避免连点把分母抬高。
  int playbackAttempts = 0;
  int playbackCommits = 0;
  int recoverCommits = 0;
  int nativeCompletions = 0;
  int autoAdvanceCommits = 0;
  int autoAdvanceFailures = 0;

  double? get playbackSuccessRate =>
      playbackAttempts == 0 ? null : playbackCommits / playbackAttempts;

  double? get autoAdvanceSuccessRate =>
      nativeCompletions == 0 ? null : autoAdvanceCommits / nativeCompletions;

  Duration _mediaDuration(PlaybackEvent event, Duration fallback) {
    final decoded = event.duration;
    return decoded != null && decoded > Duration.zero ? decoded : fallback;
  }

  void _onPlaybackEvent(PlaybackEvent event) {
    // just_audio exposes no native entry ID. With one controlled source, accept
    // only the live playback snapshot for the acknowledged load, never a queued
    // old stream notification or a mixed structural/index snapshot.
    //
    // 武装窗口内原生是两子源，故用宽判据；但 index 仍要求 0——过界后的
    // index==1 快照由 _onNativeBoundary 处理，不从这里提交。
    if (_disposed ||
        _isSeeking ||
        _isScrubbing ||
        !_ownsPlaybackWindow ||
        !identical(event, audioPlayer.playbackEvent) ||
        event.currentIndex != 0) {
      return;
    }
    final last = _lastMediaEventTime;
    if (last != null && event.updateTime.isBefore(last)) return;
    _lastMediaEventTime = event.updateTime;
    if (isPreparing) {
      if (isPersonalFmActive &&
          _nativeSourceIsCommitted &&
          event.processingState == ProcessingState.completed) {
        _fmCompleted = true;
      } else if (_nativeSourceIsCommitted) {
        duration = _mediaDuration(event, duration);
        _setPositionBase(audioPlayer.position, playing: isPlaying);
      }
      return;
    }
    duration = _mediaDuration(event, duration);
    _setPositionBase(audioPlayer.position, playing: isPlaying);
    final lease = _transitions.lease;
    notifyListeners();
    if (event.processingState == ProcessingState.completed &&
        audioPlayer.processingState == ProcessingState.completed) {
      if (_armedNext != null) {
        // 武装了但原生**没有**发生过界（index 仍为 0，例如平台不支持自动过渡
        // 或追加的子源加载失败）：撤销武装并回落到显式的「播完」路径。
        // 若直接 return，会永久停在两子源——既不提交，也不再续播。
        unawaited(_fallbackCompletedWhileArmed(lease));
        return;
      }
      unawaited(_handleCompleted(lease));
    }
  }

  /// 已武装却收到 index==0 的播完事件：撤销武装后走正常自动续播。
  Future<void> _fallbackCompletedWhileArmed(TransitionLease? lease) async {
    _traceTransition('boundary_missing_at_completion');
    await _dropArmedNext();
    if (_disposed) return;
    await _handleCompleted(lease);
  }

  /// 原生播放错误后的恢复。
  ///
  /// **为什么必须有**：本地候选（已下载 / 播放缓存 / 本地音乐）现在也会武装。
  /// 若该文件在武装后、过界前被清理或损坏，ExoPlayer 准备失败会把原生状态
  /// 推到 `idle`，于是 [_onPlaybackEvent] 里那条 `completed` 兜底永远不会命中，
  /// `_armedNext` 一直非空——它同时挡住 `_armNextSourceIfNeeded` 与
  /// `_prepareNextSourceIfNeeded`，表现为**永久卡死**：不续播、不重新武装，
  /// UI 还停在上一首。
  ///
  /// 两种时序都要覆盖：
  /// 1. 过界前第二子源准备失败（错误属于 index 1 的已武装候选）；
  /// 2. 过界已提交、但提交的本地文件随后加载/解码失败。
  Future<void> _recoverFromPlaybackError(PlayerException error) async {
    if (_disposed || _handlingBoundary || isPreparing) return;
    final armed = _armedNext;
    if (armed != null) {
      // 时序 1：撤销武装令牌（否则它永久挡住后续预解析与重新武装），
      // 作废损坏的本地候选，并清掉预解析让下一轮按网络重新解析。
      await _dropArmedNext();
      if (_disposed) return;
      if (armed.isLocal) {
        try {
          await downloadController?.invalidateLocalSource(
            armed.song,
            armed.quality,
            path: armed.url,
          );
        } catch (_) {}
      }
      _clearPreparedNext();
      _prepareNextCooldownUntil.remove(armed.songKey);
      if (_disposed) return;
      _traceTransition(
        'error_recover',
        detail:
            'stage=armed song=${armed.songKey} local=${armed.isLocal} '
            'code=${error.code}',
      );
      // 原生因错误停摆时按「下一曲」显式续播；若上一首仍在正常播放，
      // 只撤销候选即可，交给正常过界路径处理。
      if (!audioPlayer.playing) {
        await next();
      }
      return;
    }
    // 时序 2：只作废已提交的失败路径，重新匹配可用副本。
    final song = currentSong;
    final localPath = _committedLocalPath;
    if (song == null || localPath == null) return;
    // 同一首歌只自动恢复一次：避免损坏文件把「重载→报错」打成死循环。
    final key = _songKey(song);
    if (_recoveringErrorFor == key) return;
    _recoveringErrorFor = key;
    final entry = currentEntryId;
    final generation = _playRequestGeneration;
    _traceTransition(
      'error_recover',
      detail: 'stage=committed song=$key local=$localPath code=${error.code}',
    );
    try {
      await downloadController?.invalidateLocalSource(
        song,
        playbackQuality,
        path: localPath,
      );
    } catch (_) {}
    if (_disposed ||
        entry != currentEntryId ||
        generation != _playRequestGeneration) {
      return;
    }
    await _playSong(
      song,
      queue: queue,
      queueIndex: currentIndex,
      reason: 'error_recover',
      preserveProgress: true,
      quality: playbackQuality,
    );
  }

  /// 预加载歌曲：剩余时长进入 30 秒窗口后，后台解析下一曲的播放地址，
  /// 自动切歌时直接使用，省去一次网络往返。解析失败静默忽略，
  /// 切歌走正常解析路径（含音质降级），不影响正常播放。
  Future<void> _prepareNextSourceIfNeeded() async {
    if (_disposed ||
        _preparedNext != null ||
        _sleepFinishCurrentSong ||
        _preparingNextSource ||
        (!isPersonalFmActive && playbackMode == PlaybackMode.singleLoop) ||
        !isPlaying ||
        isPreparing ||
        currentSong == null) {
      return;
    }
    if (duration <= Duration.zero) {
      return;
    }
    final remaining = duration - position;
    if (remaining > const Duration(seconds: 30) ||
        remaining < const Duration(seconds: 3)) {
      return;
    }

    _preparingNextSource = true;
    final serial = ++_prepareNextSerial;
    final ownerEntryId = currentEntryId;
    if (ownerEntryId == null) {
      _preparingNextSource = false;
      return;
    }
    final queueRevision = _queueRevision;
    final requestedQuality = audioQuality;
    var nextKey = '';
    try {
      final fm = _peekFmNext();
      final next = isPersonalFmActive ? fm?.track.song : await _nextSong();
      if (serial != _prepareNextSerial || next == null || currentSong == null) {
        return;
      }
      nextKey = _songKey(next);
      if (nextKey == _songKey(currentSong!)) {
        return;
      }
      // 冷却按**下一曲 key** 判定：与失败曲目无关的操作（切播放模式、刷新
      // 队列、换音质、关开关）不得清空它，否则下一个刻度会立刻重试同一首
      // 已确认失败的曲目。
      final cooldownUntil = _prepareNextCooldownUntil[nextKey];
      if (cooldownUntil != null && _transitionClock.elapsed < cooldownUntil) {
        return;
      }
      _metadataNext = next;
      _metadataQualities[_metadataSongKey(next)] = audioQuality;
      _retainMetadataWindow();
      final metadataKey =
          '${_playbackLoudness.generation}:$_queueRevision:${_lyricKey(next)}:${audioQuality.name}:$volumeNormalizationEnabled';
      if (_metadataPrefetchKey != metadataKey) {
        _metadataPrefetchKey = metadataKey;
        final cover = next.coverUrl;
        if (cover != null && cover.isNotEmpty) {
          unawaited(ArtworkCacheService.instance.load(cover));
        }
        unawaited(
          _fetchLyrics(next).then<void>(
            (_) {},
            onError: (Object error, StackTrace stack) {
              debugPrint('[KA Music][prefetch] lyrics failed: $error');
            },
          ),
        );
        if (!gaplessPlaybackEnabled && volumeNormalizationEnabled) {
          final local = downloadController?.localSourceFor(next, audioQuality);
          _restoreLocalLoudness(next, audioQuality, local?.loudness);
        }
      }
      if (!gaplessPlaybackEnabled) return;
      var quality = audioQuality;
      // 本地文件与播放缓存同样必须产出候选：`_armNextSourceIfNeeded` 的首个
      // 门槛就是 `_preparedNext != null`，早期在这里静默 `return` 会让「下一曲
      // 已缓存」这一**最常见**的情况永不武装——而每首歌播满 30 秒就会被
      // `_schedulePlaybackCache` 自动写进播放缓存，重复听的歌单几乎首首命中。
      // 实机症状：零 `prefetch_ready` / 零 `armed_next`，过界全走显式重载。
      String url;
      LoudnessData? loudness;
      final status =
          next.source != SongSource.local && downloadController != null
          ? await networkStatus()
          : NetworkStatus.online;
      var local = next.source == SongSource.local
          ? null
          : downloadController?.localSourceFor(next, quality);
      if (status != NetworkStatus.online && local == null) {
        for (final other in AudioQuality.values.reversed) {
          local = downloadController?.localSourceFor(next, other);
          if (local != null) {
            quality = other;
            break;
          }
        }
        if (local == null && status == NetworkStatus.offline) {
          throw const _PrefetchUnavailable();
        }
      }
      if (next.source == SongSource.local) {
        // 本地音乐：路径即地址，不经过网络，也没有可预取的响度。
        url = next.id;
      } else if (local != null) {
        // Cached audio still needs metadata prefetch for older cache indexes.
        if (status == NetworkStatus.online) {
          _restoreLocalLoudness(next, quality, local.loudness);
        }
        url = local.path;
        loudness = local.loudness;
      } else if (next.isCloudDrive) {
        final playUrl = await _api.cloudSongUrl(next);
        if (playUrl.url.isEmpty) throw const _PrefetchUnavailable();
        url = playUrl.url;
        loudness = playUrl.loudness;
      } else {
        final playUrl = await _api.songUrl(next, quality: quality);
        if (playUrl.url.isEmpty) throw const _PrefetchUnavailable();
        url = playUrl.url;
        loudness = playUrl.loudness;
      }
      if (_disposed ||
          serial != _prepareNextSerial ||
          ownerEntryId != currentEntryId ||
          !_isNextSourceCurrent(fm, queueRevision) ||
          requestedQuality != audioQuality ||
          !gaplessPlaybackEnabled) {
        return;
      }
      _loudnessLookup.put(_loudnessKey(next, quality), loudness);
      // Pure cache result: no native source, UI, history or gain writes.
      _preparedNext = _PreparedNextSource(
        song: next,
        songKey: nextKey,
        ownerEntryId: ownerEntryId,
        queueRevision: queueRevision,
        requestRevision: serial,
        requestedQuality: requestedQuality,
        url: url,
        quality: quality,
        fm: fm,
        loudness: loudness,
        isLocal: next.source == SongSource.local || local != null,
      );
      _traceTransition(
        'prefetch_ready',
        detail:
            'next=$nextKey local=${next.source == SongSource.local || local != null}',
      );
    } catch (_) {
      // 预解析失败：对该**下一曲**冷却 15 秒后重试，避免窗口内每个刻度都重试。
      // 按 key 记录：与失败曲目无关的操作不得清空它。
      if (serial == _prepareNextSerial && nextKey.isNotEmpty) {
        _prepareNextCooldownUntil[nextKey] =
            _transitionClock.elapsed + const Duration(seconds: 15);
      }
    } finally {
      if (serial == _prepareNextSerial) {
        _preparingNextSource = false;
      }
    }
  }

  /// 取出与 [song] 匹配的预解析源；无论是否匹配都清空预解析状态
  /// （任何主路径播放都会使旧的预解析失效）。
  _PreparedNextSource? _consumePreparedNext(Song song) {
    final prepared = _preparedNext;
    if (prepared == null) return null;
    _preparedNext = null;
    return prepared.songKey == _songKey(song) &&
            prepared.ownerEntryId == currentEntryId &&
            _isNextSourceCurrent(prepared.fm, prepared.queueRevision) &&
            prepared.requestRevision == _prepareNextSerial &&
            prepared.requestedQuality == audioQuality
        ? prepared
        : null;
  }

  // ===== 无缝播放（原生边界交接） =====

  /// 把已预解析的下一曲追加为原生第二子源。
  ///
  /// **武装不提交**：不得改动 `currentSong` / `lyrics` / 媒体通知 / 历史 /
  /// 统计 / 响度代次——与 [_PreparedNextSource] 的「纯缓存」语义一致，
  /// 提交只由原生过界事件触发（见 [_onNativeBoundary]）。
  Future<void> _armNextSourceIfNeeded() async {
    if (_disposed ||
        !realGaplessActive ||
        _sleepFinishCurrentSong ||
        _armedNext != null ||
        _armingNextSource ||
        !isPlaying ||
        isPreparing ||
        _isSeeking ||
        _isScrubbing ||
        !_ownsLoadedSource) {
      return;
    }
    final prepared = _preparedNext;
    if (prepared == null) return;
    // **必须在武装前重新校验时间窗口**。`_preparedNext` 是纯缓存，seek 回中段
    // 后它仍然有效（seek 只清 `_armedNext`，不清候选），而窗口判定只存在于
    // `_prepareNextSourceIfNeeded`。若这里不复查，seek 回开头后下一个刻度就会
    // 立刻重新武装，违反「武装只在 remaining ∈ [3s, 30s] 内发生」这条不变量，
    // 并让下一曲在离结尾还有几分钟时就被追加。
    if (duration <= Duration.zero) return;
    final remaining = duration - position;
    if (remaining > const Duration(seconds: 30) ||
        remaining < const Duration(seconds: 3)) {
      return;
    }
    // 预解析结果只在原生仍是单子源、且仍属于已提交条目时可追加。
    if (prepared.ownerEntryId != currentEntryId ||
        !_isNextSourceCurrent(prepared.fm, prepared.queueRevision) ||
        prepared.requestRevision != _prepareNextSerial ||
        prepared.requestedQuality != audioQuality) {
      return;
    }
    final ownerEntryId = prepared.ownerEntryId;
    // 武装失败冷却：与预解析失败同一套思路，避免每个 position 刻度都重试
    // 一次注定失败的 addAudioSource。按曲目 key 记录。
    final armCooldownUntil = _armNextCooldownUntil[prepared.songKey];
    if (armCooldownUntil != null &&
        _transitionClock.elapsed < armCooldownUntil) {
      return;
    }
    _armingNextSource = true;
    try {
      await _audioHandler.armNextSource(song: prepared.song, url: prepared.url);
    } catch (error) {
      // 追加失败：保持单子源，静默降级（下一次过界走正常解析路径）。
      _traceTransition('arm_failed', detail: 'error=$error');
      _armNextCooldownUntil[prepared.songKey] =
          _transitionClock.elapsed + const Duration(seconds: 15);
      return;
    } finally {
      _armingNextSource = false;
    }
    if (_disposed ||
        !realGaplessActive ||
        ownerEntryId != currentEntryId ||
        !_isNextSourceCurrent(prepared.fm, prepared.queueRevision) ||
        prepared.requestRevision != _prepareNextSerial ||
        prepared.requestedQuality != audioQuality) {
      // 武装期间前置失效：立即撤销，避免残留第二子源。
      unawaited(_dropArmedNext());
      return;
    }
    _armedNext = _ArmedNextSource(
      song: prepared.song,
      songKey: prepared.songKey,
      ownerEntryId: ownerEntryId,
      queueRevision: prepared.queueRevision,
      requestRevision: prepared.requestRevision,
      requestedQuality: prepared.requestedQuality,
      quality: prepared.quality,
      url: prepared.url,
      loudness: prepared.loudness,
      isLocal: prepared.isLocal,
      fm: prepared.fm,
    );
    _armedAtUs = _transitionClock.elapsedMicroseconds;
    // 武装即保护：本地候选要等最多 30 秒才过界，而 `_schedulePlaybackCache`
    // 在**当前曲**的 t=30s 会调 `_prunePlayCache`。若当前曲来自网络，
    // `_activePlayCachePath` 为 null，被武装的下一曲文件就成了合法的 LRU
    // 淘汰对象——淘汰后过界时文件已不存在，正是「本地候选损坏」的输入。
    if (prepared.isLocal) {
      downloadController?.setArmedNextPath(prepared.url);
    }
    _traceTransition('armed_next', detail: 'next=${prepared.songKey}');
    notifyListeners();
  }

  /// 撤销武装：移除第二子源并清空令牌。
  ///
  /// 幂等且可重入：多处失效路径都会调用它。
  Future<void> _dropArmedNext() async {
    // 过界处理在途时不得摘除：此时 index 1 是**正在播放的 B**，不是待撤销的
    // 候选。真正的摘除由 [promoteArmedNext] 在提交之后完成。
    if (_handlingBoundary) return;
    _armedNext = null;
    downloadController?.setArmedNextPath(null);
    try {
      await _audioHandler.dropArmedNext();
    } catch (error) {
      _traceTransition('drop_armed_failed', detail: 'error=$error');
    }
  }

  /// 原生过界：A 播完、原生已在音频线程内无缝切到已武装的 B。
  ///
  /// 这是**唯一的无缝提交点**，复用 [_commitPlayback] 以保持一致。
  /// 顺序不可颠倒：必须先提交，再移除 index 0（见 [promoteArmedNext]）。
  ///
  /// **判据必须用 [PositionDiscontinuity.event]，不能用 `sequenceState`。**
  /// 实测（Android 14 / ExoPlayer）：`positionDiscontinuityStream` 与
  /// `sequenceStateStream` 都挂在 `playbackEventStream` 上，但不连续性的监听
  /// 先注册（just_audio.dart:287 vs :324），因此事件到达时
  /// `sequenceState.currentIndex` **仍是旧值 0**。早期版本据此判定
  /// `index != 1` 而拒绝了一次合法过界，退化成显式重载（实测
  /// `boundary_rejected len=2 index=0` → 143ms 的可听间隙）。
  /// [discontinuity] 为 null 表示由 positionStream 兜底触发（事件被 seek 窗口
  /// 吞掉），此时只能读 `sequenceState`。
  Future<void> _onNativeBoundary(PositionDiscontinuity? discontinuity) async {
    if (_disposed || _handlingBoundary) return;
    final armed = _armedNext;
    // 幂等：一次性令牌。同一次过渡可能被重复投递。
    if (armed == null) {
      if (discontinuity != null) {
        await _rejectUnownedBoundary(discontinuity);
      }
      return;
    }
    final sequence = audioPlayer.sequenceState;
    // 事件优先（实时值）；兜底路径读 sequenceState。
    final newIndex = discontinuity?.event.currentIndex ?? sequence.currentIndex;
    final newSource =
        (newIndex != null &&
            newIndex >= 0 &&
            newIndex < sequence.sequence.length)
        ? sequence.sequence[newIndex]
        : null;
    if (sequence.sequence.length != 2 ||
        newIndex != 1 ||
        !identical(newSource?.tag, armed.song)) {
      return;
    }
    if (armed.ownerEntryId != currentEntryId ||
        !_isNextSourceCurrent(armed.fm, armed.queueRevision) ||
        _sleepFinishCurrentSong) {
      _traceTransition(
        'boundary_rejected',
        detail:
            'len=${sequence.sequence.length} index=$newIndex '
            'seqIndex=${sequence.currentIndex}',
      );
      if (_sleepFinishCurrentSong) {
        await _finishSleepAtBoundary();
      } else {
        await _dropArmedNext();
      }
      return;
    }
    _handlingBoundary = true;
    _armedNext = null;
    // 过界时刻：原生已在音频线程内完成交接，这里只度量 Dart 侧提交+摘除。
    _boundaryAtUs = _transitionClock.elapsedMicroseconds;
    _cancelAutomaticResume();
    // 过界已由原生完成，之前的候选与序列都已失效：清掉，避免提交后
    // _preparedNext != null 卡住后续预解析（_prepareNextSourceIfNeeded 的
    // 首个门槛就是 _preparedNext == null）。
    _clearPreparedNext();
    try {
      _replacementCheckpoint = null;
      _committedSource = _ResolvedSource(
        url: armed.url,
        quality: armed.quality,
        loudness: armed.loudness,
        isLocal: armed.isLocal,
      );
      _commitPlayback(
        armed.song,
        armed.quality,
        armed.loudness,
        reason: 'native_auto_advance',
        fm: armed.fm,
        fmNatural: true,
      );
      // 原生已经过界，立即下发增益，不等待旧子源摘除。
      unawaited(_applyVolumeNormalization(reason: 'native_boundary'));
      final promotedEntry = currentEntryId;
      // 提交之后才摘除已播完的首个子源，回到单子源。
      final promoted = await _audioHandler.promoteArmedNext();
      if (_disposed || currentEntryId != promotedEntry) return;
      _activePlaylistSource = promoted;
      // 本地候选（已下载 / 播放缓存 / 本地音乐）提交后必须保护它不被 LRU 删掉：
      // 此时 `_schedulePlaybackCache` 不会介入（没有网络地址），若不显式登记，
      // 正在播放的文件会被当作普通缓存条目清理。
      downloadController?.setActivePlaybackPath(
        armed.isLocal ? armed.url : null,
      );
      downloadController?.setArmedNextPath(null);
      _committedLocalPath = armed.isLocal ? armed.url : null;
      // 过界提交不走 `_playSong`，必须在这里补齐它在提交后的两项动作：
      // 网络音源排入播放缓存、本地音源补齐响度元数据。缺了这一步，
      // 开启无缝播放后**只靠自动续播**的长听时段不会再往播放缓存写任何东西
      // （显式加载仍会写），缓存停止增长——而缓存命中与否正是
      // `_prepareNextSourceIfNeeded` 本地分支的输入。
      // 实机证据：显式加载的那首在 play_cache_index 里，随后两首
      // `native_auto_advance` 提交的曲目都不在。
      if (armed.isLocal) {
        _cancelPendingPlaybackCache();
        _restoreLocalLoudness(armed.song, armed.quality, armed.loudness);
      } else {
        _schedulePlaybackCache(
          armed.song,
          armed.quality,
          armed.url,
          loudness: armed.loudness,
        );
      }
      // 无缝程度的关键数字：armedLeadMs 是「武装 → 过界」的提前量（越大说明
      // 下一曲准备得越早）；boundaryHandleMs 是 Dart 侧提交+摘除耗时。
      // 声学接缝仍需 AudioTrack 时间戳，这两个数字只证明状态机没有拖后腿。
      final nowUs = _transitionClock.elapsedMicroseconds;
      final armedAt = _armedAtUs;
      final boundaryAt = _boundaryAtUs;
      _traceTransition(
        'native_auto_advance',
        detail:
            'song=${armed.songKey} '
            'armedLeadMs=${armedAt == null ? -1 : (boundaryAt! - armedAt) ~/ 1000} '
            'boundaryHandleMs=${boundaryAt == null ? -1 : (nowUs - boundaryAt) ~/ 1000}',
      );
      notifyListeners();
    } catch (error) {
      // 提交后摘除失败：播放器状态已前进，只报诊断，不打断播放。
      _traceTransition('native_auto_advance_failed', detail: 'error=$error');
    } finally {
      _handlingBoundary = false;
    }
  }

  /// 过界事件到达但没有武装令牌：不得让未经认领的音源继续播下去。
  ///
  /// 只有在「确实存在第二子源」时才清理，其余情况（例如我们自己的 seek/
  /// 替换引发的噪声）一律忽略。索引以事件自带的快照为准，原因同
  /// [_onNativeBoundary]。
  Future<void> _rejectUnownedBoundary(
    PositionDiscontinuity discontinuity,
  ) async {
    final sequence = audioPlayer.sequenceState;
    if (sequence.sequence.length != 2) return;
    if (discontinuity.event.currentIndex != 1) return;
    if (isPersonalFmActive &&
        identical(sequence.sequence.first, _activePlaylistSource) &&
        _replacementCheckpoint == null) {
      _fmCompleted = true;
    }
    if (_sleepFinishCurrentSong) {
      await _finishSleepAtBoundary();
      return;
    }
    _traceTransition(
      'boundary_unclaimed',
      detail: 'dropping stray second source',
    );
    await _dropArmedNext();
  }

  /// 武装窗口的宽判据：单子源，或「已武装的两子源窗口」。
  ///
  /// 严格单子源的 [_ownsLoadedSource] 在武装后为 false，若直接复用会让
  /// positionStream / playbackEventStream 的更新整体停摆，表现为进度条与
  /// 桌面歌词在长达 30 秒的窗口内**冻结**。
  bool get _ownsPlaybackWindow {
    final sequence = audioPlayer.sequenceState;
    final active = _activePlaylistSource;
    if (active == null) return false;
    if (sequence.sequence.length == 1) {
      return identical(sequence.currentSource, active);
    }
    if (sequence.sequence.length == 2 && _armedNext != null) {
      // 过界前 currentSource 仍是 A；过界后是 B（提交由边界事件负责）。
      return identical(sequence.currentSource, active) ||
          sequence.currentIndex == 1;
    }
    return false;
  }

  // ===== 播放会话持久化 =====

  /// 防抖保存播放会话（队列 + 当前歌曲 + 播放模式，不含进度）。
  void _scheduleSessionPersist() {
    if (!resumePlaybackEnabled || currentSong == null) return;
    _playbackSessionDirty = true;
    _sessionSaveTimer?.cancel();
    _sessionSaveTimer = Timer(const Duration(milliseconds: 800), () {
      unawaited(_persistPlaybackSession());
    });
  }

  Future<void> _persistPlaybackSession() async {
    // 脏标记：会话内容未变化时不写盘，避免切后台等场景产生无谓 IO。
    if (!_playbackSessionDirty) return;
    final song = currentSong;
    final cache = cacheService;
    if (song == null || cache == null || !resumePlaybackEnabled) return;
    final songs = isPersonalFmActive || queue.isEmpty ? <Song>[song] : queue;
    var index = songs.indexWhere((item) => _songKey(item) == _songKey(song));
    if (index < 0) index = 0;
    try {
      await cache.write(_playbackSessionCacheKey, {
        'queue': songs.map((item) => item.toCache()).toList(),
        'currentIndex': index,
        'playbackMode': playbackMode.name,
      });
      _playbackSessionDirty = false;
    } catch (_) {}
  }

  /// 恢复上次退出时的播放会话：队列、当前歌曲与播放模式。
  /// 不自动播放，用户点击播放后从头播放当前歌曲。
  Future<void> restorePlaybackSession() async {
    if (_playbackSessionRestored || currentSong != null) return;
    _playbackSessionRestored = true;
    try {
      // 直接读偏好，避免与 _restoreSettings 的异步加载产生先后竞争。
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool(_resumePlaybackSettingKey) ?? true)) return;
      final cache = cacheService;
      if (cache == null) return;
      final cached = await cache.read<Map<String, dynamic>>(
        _playbackSessionCacheKey,
        decode: (json) => json,
        ttl: null,
      );
      final payload = cached?.data;
      if (payload == null) return;
      final songs = asList(
        payload['queue'],
      ).whereType<Map<String, dynamic>>().map(Song.fromCache).toList();
      if (songs.isEmpty) return;
      final index = (asInt(payload['currentIndex']) ?? 0)
          .clamp(0, songs.length - 1)
          .toInt();
      final song = songs[index];
      queue = songs;
      currentSong = song;
      _selectNormalizationSource(song, audioQuality, force: true);
      playbackMode = PlaybackMode.values.firstWhere(
        (mode) => mode.name == payload['playbackMode'],
        orElse: () => PlaybackMode.playlistLoop,
      );
      // 同步通知栏队列与媒体元数据；processingState 仍为 idle，
      // audio_service 不会因此显示通知或开始播放。
      await _audioHandler.setSongQueue(
        queueSongs: queue,
        queueIndex: index,
        currentSong: song,
      );
      notifyListeners();
    } catch (_) {}
  }

  /// Drop account-specific playback state and its persistent snapshot on logout.
  Future<void> clearSessionForLogout() async {
    _cancelAutomaticResume();
    _settleListeningSession();
    // 账号离开：清掉 FM 候选并撤下预备源，不留下上一账号的推荐。
    final invalidateFm = _invalidatePersonalFm();
    _committedSource = null;
    _replacementCheckpoint = null;
    unawaited(cloudPlaybackSync?.onAccountChanged());
    unawaited(cloudPlaybackSync?.flushGradeTime());
    _cancelPendingPlaybackCache();
    _sessionSaveTimer?.cancel();
    _playbackSessionDirty = false;
    ++_playRequestGeneration;
    ++_loadSerial;
    _transitions.reset();
    _clearPreparedNext();
    _lastCommittedSong = null;
    queue = const <Song>[];
    currentSong = null;
    lyrics = const <LyricLine>[];
    isLoadingLyrics = false;
    position = Duration.zero;
    duration = Duration.zero;
    isPlaying = false;
    isBuffering = false;
    _committedQueueIndex = -1;
    await invalidateFm;
    await _sourceLoadChain;
    try {
      await _audioHandler.stop();
      await _audioHandler.setSongQueue(
        queueSongs: const <Song>[],
        queueIndex: 0,
      );
    } catch (_) {
      // Authentication cleanup must still complete if the native player fails.
    }
    final cache = cacheService;
    if (cache != null) {
      try {
        await cache.remove(_playbackSessionCacheKey);
      } catch (_) {}
    }
    notifyListeners();
  }

  Future<void> setResumePlaybackEnabled(bool enabled) async {
    if (resumePlaybackEnabled == enabled) return;
    resumePlaybackEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_resumePlaybackSettingKey, enabled);
    if (!enabled) {
      _sessionSaveTimer?.cancel();
      _playbackSessionDirty = false;
      // 清除已保存的会话，避免之后重新开启时恢复到很旧的状态。
      final cache = cacheService;
      if (cache != null) {
        try {
          await cache.remove(_playbackSessionCacheKey);
        } catch (_) {}
      }
    }
    notifyListeners();
  }

  Future<void> setGaplessPlaybackEnabled(bool enabled) async {
    if (gaplessPlaybackEnabled == enabled) return;
    gaplessPlaybackEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_gaplessPlaybackSettingKey, enabled);
    if (!enabled) {
      // 丢弃已预解析的下一曲与在途解析；无缝播放依赖预解析结果，一并解除武装。
      _clearPreparedNext();
    }
    notifyListeners();
  }

  /// 开关真正的无缝播放（原生边界交接）。
  ///
  /// 门禁：**仅在「预加载歌曲」开启时才有意义**——没有预解析地址就没有可
  /// 追加的子源。关闭时立即解除武装，避免残留第二子源。
  Future<void> setRealGaplessPlaybackEnabled(bool enabled) async {
    if (realGaplessPlaybackEnabled == enabled) return;
    realGaplessPlaybackEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_realGaplessSettingKey, enabled);
    if (!enabled || !gaplessPlaybackEnabled) {
      await _dropArmedNext();
    }
    notifyListeners();
  }

  Future<void> setAudioQuality(
    AudioQuality quality, {
    bool reloadCurrent = false,
  }) async {
    final sameQuality = audioQuality == quality;
    if (sameQuality && !reloadCurrent) {
      return;
    }

    _invalidateNavigation();
    final settingGeneration = _playRequestGeneration;
    _cancelPendingPlaybackCache();
    audioQuality = quality;
    // 播放地址与音质绑定，音质变化后预解析的下一曲地址作废。
    _clearPreparedNext();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_audioQualitySettingKey, quality.apiValue);
    if (_disposed ||
        settingGeneration != _playRequestGeneration ||
        quality != audioQuality) {
      return;
    }
    notifyListeners();

    if (reloadCurrent &&
        currentSong != null &&
        (!sameQuality || playbackQuality != quality)) {
      await _reloadCurrentSongForQuality();
    }
  }

  /// 开关音质智能切换（播放失败时自动降级重试）。
  Future<void> setSmartQualityEnabled(bool enabled) async {
    if (smartQualityEnabled == enabled) return;
    smartQualityEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_smartQualitySettingKey, enabled);
    notifyListeners();
  }

  /// 读取本地播放统计。
  Future<PlaybackStats> getPlaybackStats() => _statsService.getStats();

  Future<CloudListeningSummary> getCloudListeningStats({
    bool refresh = false,
  }) async {
    final service = cloudListening;
    if (service == null) return const CloudListeningSummary();
    return service.load(force: refresh);
  }

  /// 清空本地播放统计。
  Future<void> clearPlaybackStats() async {
    clearPlaybackStatsLocally();
    await _statsService.clear();
  }

  /// Immediately hide cleared values while the asynchronous disk removal runs.
  void clearPlaybackStatsLocally() {
    _listeningTracker = null;
    _listeningSong = null;
    notifyListeners();
  }

  /// 读取播放历史。
  Future<List<Song>> getPlaybackHistory({int limit = 100}) =>
      _historyService.getHistory(limit: limit);

  /// 清空播放历史。
  Future<void> clearPlaybackHistory() => _historyService.clear();

  Future<void> setPlaybackSpeed(double speed) async {
    final clamped = speed.clamp(0.5, 3.0);
    if ((playbackSpeed - clamped).abs() < 0.001) {
      return;
    }
    _breakListeningContinuity();
    // 先按旧倍速结算，再从同一位置开始使用新倍速。
    _setPositionBase(smoothPosition, playing: isPlaying);
    playbackSpeed = clamped;
    await audioPlayer.setSpeed(clamped);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_playbackSpeedSettingKey, clamped);
    notifyListeners();
  }

  Future<void> setBassBoostEnabled(bool enabled) async {
    if (bassBoostEnabled == enabled) {
      return;
    }
    bassBoostEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bassBoostEnabledSettingKey, enabled);
    await _applyBassBoost();
    notifyListeners();
  }

  Future<void> setBassBoostStrength(
    double strength, {
    bool persist = true,
  }) async {
    final nextStrength = strength.clamp(0.0, 1.0);
    if ((bassBoostStrength - nextStrength).abs() < 0.001) {
      return;
    }
    bassBoostStrength = nextStrength;
    if (bassBoostEnabled) {
      unawaited(_applyBassBoost());
    }
    notifyListeners();

    if (persist) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_bassBoostStrengthSettingKey, nextStrength);
    }
  }

  Future<void> setEqualizerEnabled(bool enabled) async {
    if (equalizerEnabled == enabled) {
      return;
    }
    equalizerEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_equalizerEnabledSettingKey, enabled);
    await _applyEqualizer();
    notifyListeners();
  }

  Future<void> setEqualizerBandLevel(
    int index,
    int levelMillibels, {
    bool persist = true,
  }) async {
    if (index < 0 || index >= equalizerLevels.length) {
      return;
    }
    final clamped = levelMillibels.clamp(
      equalizerConfig.minMillibels,
      equalizerConfig.maxMillibels,
    );
    if (equalizerLevels[index] == clamped) {
      return;
    }
    equalizerLevels = List<int>.of(equalizerLevels)..[index] = clamped;
    equalizerPresetName = '自定义';
    if (equalizerEnabled) {
      unawaited(_applyEqualizer());
    }
    notifyListeners();

    if (persist) {
      await _persistEqualizer();
    }
  }

  Future<void> applyEqualizerPreset(AudioEffectPreset preset) async {
    equalizerPresetName = preset.name;
    equalizerLevels = _levelsForBandCount(
      preset.levels,
      equalizerLevels.length,
    );
    await _persistEqualizer();
    if (equalizerEnabled) {
      await _applyEqualizer();
    }
    notifyListeners();
  }

  Future<void> resetEqualizer() async {
    await applyEqualizerPreset(equalizerPresets.first);
  }

  String _lyricKey(Song song) =>
      '${song.source.name}:${_songKey(song)}:${jsonEncode(_manualLyricCandidates[song.hash]?.toJson())}';

  Future<List<LyricLine>> _fetchLyrics(Song song, {bool force = false}) {
    _retainMetadataWindow();
    final key = _lyricKey(song);
    if (!force) {
      final cached = _lyricMemory[key];
      if (cached != null) return Future.value(cached);
      final pending = _lyricRequests[key];
      if (pending != null) return pending;
    }
    late final Future<List<LyricLine>> request;
    request = _readLyrics(song, force: force)
        .then((lines) {
          if (!_disposed && identical(_lyricRequests[key], request)) {
            if (_retainedLyricKeys.contains(key)) {
              _lyricMemory[key] = List<LyricLine>.unmodifiable(lines);
            }
          }
          return lines;
        })
        .whenComplete(() {
          if (identical(_lyricRequests[key], request)) {
            _lyricRequests.remove(key);
          }
        });
    _lyricRequests[key] = request;
    return request;
  }

  Future<List<LyricLine>> _readLyrics(Song song, {required bool force}) async {
    if (song.source == SongSource.local) {
      final dot = song.id.lastIndexOf('.');
      final path = dot < 0 ? song.id : song.id.substring(0, dot);
      final file = File('$path.lrc');
      if (!await file.exists()) return const [];
      return parseLyrics(
        utf8.decode(await file.readAsBytes(), allowMalformed: true),
      );
    }
    final cache = cacheService;
    final key = 'cache_lyric_v9_${Uri.encodeComponent(_lyricKey(song))}';
    if (!force && cache != null) {
      try {
        final cached = await cache.read<List<LyricLine>>(
          key,
          decode: (json) => (json['lines'] as List? ?? const [])
              .whereType<Map<String, dynamic>>()
              .map(LyricLine.fromCache)
              .toList(),
          ttl: null,
        );
        if (cached != null && cached.data.isNotEmpty) return cached.data;
      } catch (_) {}
    }
    final manual = _manualLyricCandidates[song.hash];
    final lines = manual != null
        ? await _api.lyricsFromCandidate(manual)
        : await _api.lyrics(song, isCancelled: () => _disposed);
    if (!_disposed && cache != null && lines.isNotEmpty) {
      unawaited(
        cache
            .write(key, {'lines': lines.map((l) => l.toCache()).toList()})
            .catchError((Object error, StackTrace stack) {
              debugPrint(
                '[KA Music][prefetch] lyric cache write failed: $error',
              );
            }),
      );
    }
    return lines;
  }

  Future<void> loadLyrics(Song song, {bool force = false}) async {
    final generation = ++_lyricsLoadGeneration;
    final key = _lyricKey(song);
    final entryId = currentEntryId;
    bool current() =>
        !_disposed &&
        generation == _lyricsLoadGeneration &&
        entryId == currentEntryId &&
        currentSong != null &&
        _lyricKey(currentSong!) == key;
    if (!current()) return;
    isLoadingLyrics = true;
    notifyListeners();
    try {
      final lines = await _fetchLyrics(song, force: force);
      if (!current()) return;
      lyrics = _visibleLyrics(lines);
    } catch (error) {
      debugPrint('[KA Music][lyrics] load failed: $error');
    } finally {
      if (current()) {
        isLoadingLyrics = false;
        notifyListeners();
        _syncDesktopLyrics();
      }
    }
  }

  Future<void> togglePlay() async {
    // 手动操作优先于自动恢复。
    _cancelAutomaticResume();
    if (isPersonalFmActive && _fmCompleted) {
      await next();
      return;
    }
    if (audioPlayer.playing) {
      await _audioHandler.pause();
      return;
    }
    final generation = _playRequestGeneration;
    // 接续播放恢复的歌曲尚未加载音源、或原生音源已不属于已提交条目
    // （替换后被取代的残留）：走完整加载，避免播错歌。
    if ((audioPlayer.processingState == ProcessingState.idle ||
            !_ownsLoadedSource ||
            !_nativeSourceIsCommitted) &&
        currentSong != null) {
      await _playSong(currentSong!, reason: 'replay');
      return;
    }
    if (audioPlayer.processingState == ProcessingState.completed &&
        currentSong != null) {
      await _playSong(currentSong!, reason: 'replay');
      return;
    }
    if (generation != _playRequestGeneration) return;
    await _audioHandler.play();
  }

  void previewSeek(Duration position) {
    _transitions.seek();
    _invalidateNavigation();
    _breakListeningContinuity();
    _isScrubbing = true;
    _isSeeking = true;
    // 拖拽预览只更新进度/歌词监听器，避免每个 pointer move 重建整个播放器。
    _setPositionBase(position, playing: false);
  }

  Future<void> seek(Duration position) async {
    final serial = ++_seekSerial;
    final entryId = currentEntryId;
    _transitions.seek();
    _invalidateNavigation();
    _traceTransition('seek_start');
    final target = _clampPosition(position);
    seekRevision++;
    _breakListeningContinuity();
    _isScrubbing = false;
    _isSeeking = true;
    _resetProgressWatch();
    _setPositionBase(target, playing: isPlaying);
    notifyListeners();

    // 提交 seek 后不等待平台完成：位置、进度条和歌词立即以目标时间继续，
    // 原生播放器的异步确认只负责在完成后解除 position stream 的抑制。
    unawaited(
      _audioHandler
          .seekDirect(target)
          .whenComplete(() {
            if (_disposed ||
                serial != _seekSerial ||
                entryId != currentEntryId) {
              return;
            }
            _lastMediaEventTime = audioPlayer.playbackEvent.updateTime;
            _traceTransition('seek_completed');
            _setPositionBase(target, playing: isPlaying);
            _lastDesktopLyricIndex = -1;
            _maybeSyncDesktopLyricFromPosition();
            _isSeeking = false;
            _isScrubbing = false;
            // 只在一次 seek 最终完成时发送语义状态更新。
            notifyListeners();
          })
          .catchError((Object error, StackTrace stackTrace) {
            if (_disposed ||
                serial != _seekSerial ||
                entryId != currentEntryId) {
              return;
            }
            _isSeeking = false;
            _isScrubbing = false;
          }),
    );
  }

  Future<void> next() async {
    _cancelAutomaticResume();
    _audioHandler.invalidatePendingPlay();
    final generation = ++_playRequestGeneration;
    if (isPersonalFmActive) {
      await _advancePersonalFm(generation, natural: false);
      return;
    }
    final selected =
        _preparedNext?.song ??
        (playbackMode == PlaybackMode.shuffle &&
                _shuffleContext == '$currentEntryId:$_queueRevision'
            ? _shuffleNext
            : null);
    final prepared = selected == null ? null : _consumePreparedNext(selected);
    // Freeze the shuffle choice before invalidating outstanding prefetch work.
    final pending = selected != null
        ? Future<Song?>.value(selected)
        : _nextSong();
    _clearPreparedNext();
    final lease = _transitions.lease;
    final song = await pending;
    if (_disposed ||
        generation != _playRequestGeneration ||
        (lease != null && !_transitions.isCurrent(lease)) ||
        song == null) {
      return;
    }
    await _playSong(
      song,
      queue: queue,
      prepared: prepared,
      queueIndex: _nextQueueIndex(song),
      reason: 'manual_next',
    );
  }

  int _nextQueueIndex(Song song) {
    final next = currentIndex + 1;
    if (playbackMode != PlaybackMode.shuffle &&
        next < queue.length &&
        next >= 0 &&
        identical(queue[next], song)) {
      return next;
    }
    final identicalIndex = queue.indexWhere((item) => identical(item, song));
    return identicalIndex >= 0 ? identicalIndex : queue.indexOf(song);
  }

  Future<void> previous() async {
    _cancelAutomaticResume();
    _audioHandler.invalidatePendingPlay();
    ++_playRequestGeneration;
    _clearPreparedNext();
    if (isPersonalFmActive) {
      final session = _fmSession!;
      final previous = session.peekPrevious();
      if (previous == null) {
        await seek(Duration.zero);
      } else {
        await _playSong(
          previous.song,
          fm: (
            session: session,
            track: previous,
            source: PersonalFmTrackSource.history,
          ),
          reason: 'manual_previous',
        );
      }
      return;
    }
    final index = currentIndex;
    if (index > 0) {
      await _playSong(
        queue[index - 1],
        queue: queue,
        queueIndex: index - 1,
        reason: 'manual_previous',
      );
    } else {
      await seek(Duration.zero);
    }
  }

  Future<void> _handleCompleted(TransitionLease? lease) async {
    if (_disposed ||
        isPreparing ||
        _isSeeking ||
        _isScrubbing ||
        currentSong == null ||
        !audioPlayer.playing ||
        !_ownsLoadedSource ||
        !_transitions.consumeCompletion(lease)) {
      return;
    }
    nativeCompletions++;
    if (isPersonalFmActive) _fmCompleted = true;
    _traceTransition('native_completed');
    _cancelAutomaticResume();
    final generation = _playRequestGeneration;
    try {
      if (_sleepFinishCurrentSong) {
        await _finishSleepAtBoundary();
        return;
      }
      if (isPersonalFmActive) {
        await _advancePersonalFm(generation, natural: true);
        return;
      }
      final nextSong = playbackMode == PlaybackMode.singleLoop
          ? currentSong
          : (_preparedNext?.song ?? await _nextSong());
      if (_disposed ||
          generation != _playRequestGeneration ||
          !_transitions.isCurrent(lease) ||
          nextSong == null) {
        return;
      }
      final index = playbackMode == PlaybackMode.singleLoop
          ? currentIndex
          : _nextQueueIndex(nextSong);
      final prepared = _consumePreparedNext(nextSong);
      final entryBefore = currentEntryId;
      await _playSong(
        nextSong,
        queue: queue,
        prepared: prepared,
        queueIndex: index,
        reason: 'native_completed',
      );
      // _playSong 不抛异常：失败时它设置 errorMessage 并回滚。因此自动续播的
      // 成败必须按"是否真的提交了目标歌曲"判定，而不是按是否抛异常。
      if (_disposed) return;
      if (currentSong != nextSong || currentEntryId == entryBefore) {
        autoAdvanceFailures++;
        _traceTransition(
          'completion_reject',
          detail: 'outcome=failed_to_commit',
        );
      }
    } catch (error) {
      if (_disposed || !_transitions.isCurrent(lease)) return;
      autoAdvanceFailures++;
      errorMessage = playbackFailureMessage(_classifyLoadFailure(error));
      _traceTransition(
        'completion_reject',
        detail: 'failure=${_classifyLoadFailure(error).name}',
      );
      notifyListeners();
    }
  }

  Future<void> _finishSleepAtBoundary() async {
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    sleepTimerRemaining = null;
    if (isPersonalFmActive) {
      _fmCompleted = true;
      _departFmTrack(_fmSession!);
    }
    _setSleepTimerUiState();
    notifyListeners();
    await _audioHandler.pause();
    await _dropArmedNext();
  }

  // No position timer: split Dart position/duration streams cannot prove a
  // native end or stagnation. Never skip the last 750/220ms by estimation.

  /// 换音质：走同一条加载状态机，只是显式保持进度。
  Future<void> _reloadCurrentSongForQuality() async {
    final song = currentSong;
    if (song == null) return;
    await _playSong(
      song,
      preserveProgress: true,
      quality: audioQuality,
      reason: 'quality',
    );
  }

  Future<void> _setupAudioSessionListeners() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(_audioSessionConfiguration);
      // just_audio 内置打断处理已关闭（handleInterruptions: false），
      // 暂停/恢复策略由本监听统一实现：
      // - begin/end(duck)：收到回调时由应用降音/恢复；系统自动 duck 无需回调；
      // - begin(pause/unknown)：记录打断时是否在播放并暂停；
      //   阻止打断模式则不暂停，立即重新请求焦点抢回，
      //   请求被拒（来电等系统级打断）时让位暂停；
      // - end(pause/unknown)：焦点已随 GAIN 归还，立即恢复播放，
      //   仅当打断时在播放且（自动恢复开启或阻止打断模式）；
      // - 拔耳机（becomingNoisy）：固定暂停，不自动恢复，避免扬声器外放。
      _interruptionSub = session.interruptionEventStream.listen((event) {
        if (event.type == AudioInterruptionType.duck) {
          _setDucked(event.begin);
          return;
        }
        _setDucked(false);
        if (event.begin) {
          _autoResumeTimer?.cancel();
          _wasPlayingOnInterruptionBegin =
              _wasPlayingOnInterruptionBegin ||
              audioPlayer.playing ||
              isPreparing;
          ++_playRequestGeneration;
          isPreparing = false;
          _preparingSongKey = null;
          _audioHandler.invalidatePendingPlay();
          if (!_wasPlayingOnInterruptionBegin || currentSong == null) {
            return;
          }
          if (!audioInterruptionEnabled) {
            unawaited(_reclaimAudioFocus());
          } else {
            unawaited(_audioHandler.pauseForInterruption());
          }
        } else {
          final shouldResume =
              _wasPlayingOnInterruptionBegin &&
              (autoResumeAfterInterruption || !audioInterruptionEnabled);
          _wasPlayingOnInterruptionBegin = false;
          if (!shouldResume || currentSong == null) {
            return;
          }
          if (!isPlaying && !isPreparing) {
            unawaited(_audioHandler.play());
          }
        }
      });
      _becomingNoisySub = session.becomingNoisyEventStream.listen((_) {
        // 即使正在加载或等候焦点，也必须撤销播放意图。
        unawaited(_audioHandler.pause());
      });
      _devicesChangedSub = session.devicesChangedEventStream.listen((event) {
        if (!autoPlayOnDeviceConnected || currentSong == null) {
          return;
        }
        if (!event.devicesAdded.any(_isExternalOutputAudioDevice)) {
          return;
        }
        _autoResumeTimer?.cancel();
        _autoResumeTimer = Timer(const Duration(milliseconds: 500), () {
          if (!isPlaying && !isPreparing && currentSong != null) {
            unawaited(_audioHandler.play());
          }
        });
      });
    } catch (_) {
      // AudioSession not available on this platform
    }
  }

  /// 阻止打断模式：焦点被抢后立即重新请求，成功则播放全程不中断；
  /// 被拒（来电等系统级打断）时让位暂停，结束后由 end 事件恢复。
  Future<void> _reclaimAudioFocus() async {
    try {
      // 与通知栏/手动播放共用串行焦点入口，避免旧 native 请求假成功。
      await _audioHandler.reclaimAudioFocus();
    } catch (_) {
      // AudioSession not available on this platform
    }
  }

  bool _isExternalOutputAudioDevice(AudioDevice device) {
    if (!device.isOutput) return false;
    return const {
      'wiredHeadset',
      'wiredHeadphones',
      'bluetoothSco',
      'bluetoothA2dp',
      'bluetoothLe',
      'usbAudio',
      'dock',
      'airPlay',
      'hdmi',
      'hdmiArc',
      'displayPort',
      'carAudio',
      'auxLine',
      'thunderbolt',
    }.contains(device.type.name);
  }

  /// 根据打断设置生成 AudioSessionConfiguration。
  ///
  /// 导航播报不暂停：支持自动 duck 的 Android 由系统处理，
  /// 其他情况下在 duck 回调中按音量均衡后的基础音量降音/恢复。
  /// 暂停/恢复策略全部由 [_setupAudioSessionListeners] 实现。
  AudioSessionConfiguration get _audioSessionConfiguration {
    if (audioInterruptionEnabled) {
      return const AudioSessionConfiguration.music();
    }
    // 阻止打断模式：声明需要独占音频焦点，不因降音暂停
    return const AudioSessionConfiguration(
      androidAudioAttributes: AndroidAudioAttributes(
        contentType: AndroidAudioContentType.music,
        usage: AndroidAudioUsage.media,
      ),
      androidAudioFocusGainType: AndroidAudioFocusGainType.gain,
      // 不因其他 App 降音而暂停
      androidWillPauseWhenDucked: false,
    );
  }

  Future<void> setAudioInterruptionEnabled(bool enabled) async {
    if (audioInterruptionEnabled == enabled) return;
    audioInterruptionEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_audioInterruptionEnabledSettingKey, enabled);
    // 设置变更后立即重新配置 AudioSession，使新策略生效
    unawaited(_reconfigureAudioSession());
    notifyListeners();
  }

  /// 重新配置 AudioSession 以应用最新的打断策略。
  Future<void> _reconfigureAudioSession() async {
    try {
      final session = await AudioSession.instance;
      await session.configure(_audioSessionConfiguration);
    } catch (_) {
      // AudioSession not available on this platform
    }
  }

  Future<void> setAutoResumeAfterInterruption(bool enabled) async {
    if (autoResumeAfterInterruption == enabled) return;
    autoResumeAfterInterruption = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoResumeAfterInterruptionSettingKey, enabled);
    notifyListeners();
  }

  Future<void> setAutoPlayOnDeviceConnected(bool enabled) async {
    if (autoPlayOnDeviceConnected == enabled) return;
    autoPlayOnDeviceConnected = enabled;
    if (!enabled) _autoResumeTimer?.cancel();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_autoPlayOnDeviceConnectedSettingKey, enabled);
    notifyListeners();
  }

  Future<void> setDesktopLyricsEnabled(bool enabled) async {
    if (desktopLyricsEnabled == enabled) return;
    desktopLyricsEnabled = enabled;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_desktopLyricsEnabledSettingKey, enabled);
    notifyListeners();

    if (enabled) {
      final hasPermission = await _desktopLyrics.checkPermission();
      if (!hasPermission) {
        desktopLyricsEnabled = false;
        await prefs.setBool(_desktopLyricsEnabledSettingKey, false);
        notifyListeners();
        await _desktopLyrics.requestPermission();
        return;
      }
      final song = currentSong;
      if (song != null) {
        await _syncDesktopLyricsVisibility();
      }
    } else {
      await _desktopLyrics.hide();
    }
  }

  bool get _shouldShowDesktopLyrics {
    return desktopLyricsEnabled &&
        currentSong != null &&
        (!_isAppForeground || _desktopLyricsPreviewVisible);
  }

  Future<void> _syncDesktopLyricsVisibility() async {
    if (!_shouldShowDesktopLyrics) {
      await _desktopLyrics.hide();
      return;
    }

    final song = currentSong;
    if (song == null) return;
    final shown = await _desktopLyrics.show(
      title: song.title,
      artist: song.artist,
    );
    if (shown) {
      _syncDesktopLyrics();
      _syncDesktopPlayState();
      _syncDesktopKaraokeProgress();
    }
  }

  void _syncDesktopLyrics() {
    if (!_shouldShowDesktopLyrics) return;
    final index = activeLyricIndex;
    if (lyrics.isEmpty) {
      _desktopLyrics.updateLyrics(current: '', next: '');
      return;
    }
    final current = lyrics[index.clamp(0, lyrics.length - 1)].text;
    final nextIndex = index + 1;
    final next = nextIndex < lyrics.length ? lyrics[nextIndex].text : '';
    _desktopLyrics.updateLyrics(current: current, next: next);
  }

  void _syncDesktopPlayState() {
    if (!_shouldShowDesktopLyrics) return;
    _desktopLyrics.updatePlayState(isPlaying: isPlaying);
  }

  int _lastDesktopLyricIndex = -1;

  void _maybeSyncDesktopLyricFromPosition() {
    if (!_shouldShowDesktopLyrics || lyrics.isEmpty) return;
    final index = activeLyricIndex;
    if (index != _lastDesktopLyricIndex) {
      _lastDesktopLyricIndex = index;
      _syncDesktopLyrics();
      _syncDesktopKaraokeProgress();
    }
  }

  void _syncDesktopKaraokeProgress() {
    if (!_shouldShowDesktopLyrics || lyrics.isEmpty) return;
    final index = activeLyricIndex;
    final line = lyrics[index.clamp(0, lyrics.length - 1)];
    final position = smoothPosition;
    final lineDuration = line.duration ?? _estimatedLineDuration(index);

    if (line.words.isEmpty) {
      // No word-level data: estimate progress from line duration
      final lineStart = line.time.inMilliseconds;
      final lineDurationMs = lineDuration?.inMilliseconds ?? 0;
      if (lineDurationMs > 0) {
        final elapsed = position.inMilliseconds - lineStart;
        final progress = (elapsed / lineDurationMs).clamp(0.0, 1.0);
        _desktopLyrics.updateKaraokeProgress(
          progress: progress,
          lineDuration: lineDuration,
          isPlaying: isPlaying,
        );
      } else {
        _desktopLyrics.updateKaraokeProgress(
          progress: 1.0,
          lineDuration: null,
          isPlaying: isPlaying,
        );
      }
    } else {
      // Word-level: find active word and compute progress
      final lineStart = line.time.inMilliseconds;
      final lineDurationMs = lineDuration?.inMilliseconds ?? 0;
      if (lineDurationMs > 0) {
        final elapsed = position.inMilliseconds - lineStart;
        final progress = (elapsed / lineDurationMs).clamp(0.0, 1.0);
        _desktopLyrics.updateKaraokeProgress(
          progress: progress,
          lineDuration: lineDuration,
          isPlaying: isPlaying,
        );
      }
    }
  }

  Duration? _estimatedLineDuration(int index) {
    if (index < 0 || index >= lyrics.length) {
      return null;
    }
    final explicit = lyrics[index].duration;
    if (explicit != null && explicit > Duration.zero) {
      return explicit;
    }
    if (index + 1 < lyrics.length) {
      final nextDuration = lyrics[index + 1].time - lyrics[index].time;
      if (nextDuration > Duration.zero) {
        return nextDuration;
      }
    }
    if (duration > lyrics[index].time) {
      final tailDuration = duration - lyrics[index].time;
      if (tailDuration > Duration.zero) {
        return tailDuration;
      }
    }
    return null;
  }

  Future<void> updateDesktopLyricsSettings(
    DesktopLyricsSettings settings,
  ) async {
    desktopLyricsSettings = settings;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _desktopLyricsSettingsKey,
      jsonEncode(settings.toMap()),
    );
    notifyListeners();
    await _desktopLyrics.updateSettings(settings);
  }

  bool get isDesktopLyricsSupported => DesktopLyricsService.isSupportedPlatform;

  void setAppForeground(bool isForeground) {
    if (_isAppForeground == isForeground) return;
    _isAppForeground = isForeground;
    cloudPlaybackSync?.setForeground(isForeground);
    if (isForeground) {
      unawaited(cloudPlaybackSync?.onAccountChanged());
      _maybeSyncCloudListening();
    }
    if (desktopLyricsEnabled) {
      _desktopLyrics.setAppForeground(isForeground: isForeground);
      unawaited(_syncDesktopLyricsVisibility());
    }
  }

  Future<void> flushPersistence() async {
    final wasSessionActive = _listeningTracker != null;
    if (wasSessionActive) {
      _sampleListening(audioPlayer.position, canAdvance: _canAdvanceListening);
      _settleListeningSession();
    }
    final song = currentSong;
    if (wasSessionActive && isPlaying && song != null) {
      _beginListeningSession(song);
    }
    await Future.wait([
      _historyService.flush(),
      _statsService.flush(),
      if (cloudPlaybackSync case final sync?) sync.flushGradeTime(),
      if (downloadController case final downloads?) downloads.flush(),
      // 退出/切后台时立即落盘播放会话。
      _persistPlaybackSession(),
    ]);
  }

  Future<void> setDesktopLyricsPreviewVisible(bool visible) async {
    if (_desktopLyricsPreviewVisible == visible) return;
    _desktopLyricsPreviewVisible = visible;
    await _syncDesktopLyricsVisibility();
  }

  Future<void> _handleDesktopLyricsVisibility({
    required bool visible,
    required bool userClosed,
  }) async {
    if (!userClosed || !desktopLyricsEnabled) {
      return;
    }
    desktopLyricsEnabled = false;
    _desktopLyricsPreviewVisible = false;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_desktopLyricsEnabledSettingKey, false);
    notifyListeners();
  }

  Future<bool> checkDesktopLyricsPermission() =>
      _desktopLyrics.checkPermission();

  Future<void> requestDesktopLyricsPermission() =>
      _desktopLyrics.requestPermission();

  bool get isSleepTimerActive =>
      sleepTimerRemaining != null && sleepTimerRemaining! > Duration.zero;

  bool get isSleepFinishCurrentSong => _sleepFinishCurrentSong;
  bool get sleepFinishCurrentSongOption => _sleepFinishCurrentSongOption;

  void _setSleepTimerUiState() {
    final next = SleepTimerUiState(
      remaining: sleepTimerRemaining,
      finishCurrentSong: _sleepFinishCurrentSong,
      finishOption: _sleepFinishCurrentSongOption,
      sheetFinishSong: _sleepTimerSheetFinishSong,
    );
    if (sleepTimerRemainingListenable.value != sleepTimerRemaining) {
      sleepTimerRemainingListenable.value = sleepTimerRemaining;
    }
    if (sleepTimerUiListenable.value != next) {
      sleepTimerUiListenable.value = next;
    }
  }

  void _cancelSleepTimerTicker() {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _sleepTimerEnd = null;
  }

  /// Set a sleep timer that pauses playback immediately or after current song finishes when it expires.
  void setSleepTimer(Duration duration, {bool finishCurrentSong = false}) {
    _cancelSleepTimerTicker();
    _sleepFinishCurrentSongOption = finishCurrentSong;
    _sleepTimerSheetFinishSong = finishCurrentSong;
    _sleepFinishCurrentSong = false;
    _sleepTimerEnd = DateTime.now().add(duration);
    sleepTimerRemaining = duration;
    _setSleepTimerUiState();
    notifyListeners();

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final end = _sleepTimerEnd;
      if (end == null) return;
      final remaining = end.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        if (_sleepFinishCurrentSongOption) {
          _cancelSleepTimerTicker();
          _sleepFinishCurrentSong = true;
          // 丢弃预载的下一曲，让当前曲自然播完并触发完成暂停逻辑。
          _clearPreparedNext();
          if (_fmCompleted) unawaited(_finishSleepAtBoundary());
          notifyListeners();
          _setSleepTimerUiState();
        } else {
          _executeSleepTimer();
        }
      } else {
        sleepTimerRemaining = remaining;
        _setSleepTimerUiState();
      }
    });
  }

  /// Set a sleep timer that finishes the current song, then stops.
  void setSleepTimerFinishSong(Duration duration) {
    setSleepTimer(duration, finishCurrentSong: true);
  }

  /// Update the sleep timer finish song option dynamically.
  void updateSleepTimerOption(bool finishCurrentSong) {
    _sleepTimerSheetFinishSong = finishCurrentSong;
    if (_sleepTimer == null && !_sleepFinishCurrentSong) {
      _setSleepTimerUiState();
      return;
    }
    if (_sleepFinishCurrentSong) {
      _sleepFinishCurrentSongOption = finishCurrentSong;
      if (!finishCurrentSong) {
        _executeSleepTimer();
      } else {
        notifyListeners();
        _setSleepTimerUiState();
      }
      return;
    }
    _sleepFinishCurrentSongOption = finishCurrentSong;
    notifyListeners();
    _setSleepTimerUiState();
  }

  void cancelSleepTimer() {
    _cancelSleepTimerTicker();
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    _sleepTimerSheetFinishSong = false;
    sleepTimerRemaining = null;
    notifyListeners();
    _setSleepTimerUiState();
  }

  void _executeSleepTimer() {
    _cancelAutomaticResume();
    _cancelSleepTimerTicker();
    _sleepFinishCurrentSong = false;
    _sleepFinishCurrentSongOption = false;
    _sleepTimerSheetFinishSong = false;
    sleepTimerRemaining = null;
    notifyListeners();
    _setSleepTimerUiState();
    unawaited(_audioHandler.pause());
  }

  // ── 音量均衡 ──

  Future<void> _prepareStartupGain(String reason) async {
    final entry = currentEntryId;
    final serial = _loadSerial;
    final data = _playbackLoudness.applicableData;
    // 仅提升路径需要 Android 会话。会话迟到时保留本次旁路，避免首拍后突然变响。
    if (_volNormService.enabled &&
        defaultTargetPlatform == TargetPlatform.android &&
        (_volNormService.computeGainDb(data) ?? 0) > 0.5 &&
        (_androidAudioSessionId ?? audioPlayer.androidAudioSessionId ?? 0) <=
            0) {
      final waiting = _startupSession = Completer<void>();
      await waiting.future.timeout(
        const Duration(milliseconds: 24),
        onTimeout: () {},
      );
      if (identical(_startupSession, waiting)) _startupSession = null;
      if (_disposed || entry != currentEntryId || serial != _loadSerial) return;
      if ((_androidAudioSessionId ?? audioPlayer.androidAudioSessionId ?? 0) <=
          0) {
        _bypassBoostGeneration = _playbackLoudness.generation;
      }
    }
    // 仅设备通道异常时使用上限，正常路径收到确认即播放。
    await _applyVolumeNormalization(reason: reason, beforePlay: true).timeout(
      const Duration(milliseconds: 80),
      onTimeout: () {
        if (!_disposed && entry == currentEntryId) {
          debugPrint('[KA Music][volume-norm] startup acknowledgement timeout');
        }
      },
    );
  }

  /// 为当前曲目应用音量均衡增益。
  Future<void> _applyVolumeNormalization({
    bool beforePlay = false,
    String reason = 'request',
  }) async {
    if (_disposed || (isPreparing && !beforePlay)) return;
    final serial = ++_volumeNormApplySerial;
    final generation = _playbackLoudness.generation;
    final sourceKey = _playbackLoudness.key;
    final watch = Stopwatch()..start();
    final song = currentSong;
    if (song == null) return;
    bool isCurrent() =>
        !_disposed &&
        serial == _volumeNormApplySerial &&
        generation == _playbackLoudness.generation;
    if (isPlaying && audioPlayer.processingState == ProcessingState.ready) {
      _playbackLoudness.startPlayback();
    }
    // Only admitted metadata, never the cache directly: late responses must
    // not sneak in via session callbacks after the startup window closes.
    final loudness = _bypassBoostGeneration == generation
        ? null
        : _playbackLoudness.applicableData;
    final sessionId =
        _androidAudioSessionId ?? audioPlayer.androidAudioSessionId;

    debugPrint(
      '[KA Music][volume-norm] request key=$sourceKey generation=$generation serial=$serial reason=$reason session=$sessionId lufs=${loudness?.lufs}',
    );
    // 音量和 Android 增强器使用不同通道。衰减不必等待增强器释放。
    _normalizationVolume = _volNormService.playbackVolume(loudness);
    final volumeAck = _applyPlaybackVolume().catchError((Object error) {
      debugPrint('[KA Music][volume-norm] volume apply failed: $error');
    });
    final gainLinear = await _volNormService.applyForTrack(
      audioSessionId: sessionId,
      loudness: loudness,
      isCurrent: () =>
          isCurrent() &&
          (loudness == null ||
              identical(_playbackLoudness.applicableData, loudness)),
    );
    if (!isCurrent()) {
      debugPrint(
        '[KA Music][volume-norm] stale key=$sourceKey generation=$generation serial=$serial',
      );
      return;
    }
    if (loudness != null && _playbackLoudness.applicableData == null) {
      // The native queue may have outlived the admission window. Reconcile to
      // bypass, including clearing any enhancer left by the previous source.
      unawaited(_applyVolumeNormalization(reason: 'expired'));
      return;
    }

    await volumeAck;
    if (!isCurrent()) return;
    debugPrint(
      '[KA Music][volume-norm] volume_ack key=$sourceKey generation=$generation serial=$serial gain=$_normalizationVolume elapsedMs=${watch.elapsedMilliseconds}',
    );
    if (loudness != null && gainLinear != 1.0) {
      _playbackLoudness.markApplied(generation);
    }
  }

  void _reopenNormalizationWindow() {
    ++_volumeNormApplySerial;
    _volNormService.invalidatePending();
    final key = _playbackLoudness.key;
    // A setting change is a new pipeline opportunity for the same entry: bump
    // the shared generation so in-flight work captured earlier is dropped.
    _transitions.bumpGeneration();
    _playbackLoudness.reopen(key == null ? null : _loudnessLookup.get(key));
    final song = currentSong;
    if (_volNormService.enabled && song != null) {
      final quality = _normalizationQuality ?? audioQuality;
      final local = downloadController?.localSourceFor(song, quality);
      if (local != null) {
        _restoreLocalLoudness(song, quality, local.loudness);
      }
    }
    unawaited(_applyVolumeNormalization());
  }

  /// 切换音量均衡开关；立即调度应用，不等待设置持久化。
  Future<void> setVolumeNormalizationEnabled(bool enabled) async {
    if (volumeNormalizationEnabled == enabled) return;
    volumeNormalizationEnabled = enabled;
    _volNormService.enabled = enabled;
    _reopenNormalizationWindow();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_volumeNormEnabledSettingKey, enabled);
  }

  /// 设置参考响度（-16 ~ -6 LUFS）。
  Future<void> setVolumeNormalizationRefLufs(double value) async {
    final clamped = value.clamp(-16.0, -6.0);
    if ((volumeNormalizationRefLufs - clamped).abs() < 0.1) return;
    volumeNormalizationRefLufs = clamped;
    _volNormService.referenceLufs = clamped;
    _reopenNormalizationWindow();
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_volumeNormRefLufsSettingKey, clamped);
  }

  Future<void> _restoreSettings() async {
    final prefs = await SharedPreferences.getInstance();
    addListeningTimeEnabled =
        prefs.getBool(_listenTimeSettingKey) ?? addListeningTimeEnabled;
    cloudPlaybackSync?.configure(gradeEnabled: addListeningTimeEnabled);
    audioQuality = AudioQuality.fromApiValue(
      prefs.getString(_audioQualitySettingKey),
    );
    smartQualityEnabled =
        prefs.getBool(_smartQualitySettingKey) ?? smartQualityEnabled;
    equalizerEnabled =
        prefs.getBool(_equalizerEnabledSettingKey) ?? equalizerEnabled;
    equalizerPresetName =
        prefs.getString(_equalizerPresetSettingKey) ?? equalizerPresetName;
    equalizerLevels = _restoreEqualizerLevels(
      prefs.getString(_equalizerLevelsSettingKey),
    );
    equalizerConfig = EqualizerConfig.fallback(equalizerLevels);
    bassBoostEnabled =
        prefs.getBool(_bassBoostEnabledSettingKey) ?? bassBoostEnabled;
    bassBoostStrength =
        prefs.getDouble(_bassBoostStrengthSettingKey) ?? bassBoostStrength;
    audioInterruptionEnabled =
        prefs.getBool(_audioInterruptionEnabledSettingKey) ??
        audioInterruptionEnabled;
    autoResumeAfterInterruption =
        prefs.getBool(_autoResumeAfterInterruptionSettingKey) ??
        autoResumeAfterInterruption;
    autoPlayOnDeviceConnected =
        prefs.getBool(_autoPlayOnDeviceConnectedSettingKey) ??
        autoPlayOnDeviceConnected;
    resumePlaybackEnabled =
        prefs.getBool(_resumePlaybackSettingKey) ?? resumePlaybackEnabled;
    gaplessPlaybackEnabled =
        prefs.getBool(_gaplessPlaybackSettingKey) ?? gaplessPlaybackEnabled;
    realGaplessPlaybackEnabled =
        prefs.getBool(_realGaplessSettingKey) ?? realGaplessPlaybackEnabled;
    playbackSpeed = prefs.getDouble(_playbackSpeedSettingKey) ?? playbackSpeed;
    desktopLyricsEnabled =
        prefs.getBool(_desktopLyricsEnabledSettingKey) ?? desktopLyricsEnabled;
    volumeNormalizationEnabled =
        prefs.getBool(_volumeNormEnabledSettingKey) ??
        volumeNormalizationEnabled;
    volumeNormalizationRefLufs =
        prefs.getDouble(_volumeNormRefLufsSettingKey) ??
        volumeNormalizationRefLufs;
    final lyricMode = prefs.getString('settings.lyric_display_mode');
    lyricDisplayMode = LyricDisplayMode.values.firstWhere(
      (mode) => mode.name == lyricMode,
      orElse: () => lyricDisplayMode,
    );
    final manualLyricsRaw = prefs.getString(_manualLyricCandidatesSettingKey);
    if (manualLyricsRaw != null) {
      try {
        final decoded = jsonDecode(manualLyricsRaw);
        if (decoded is Map) {
          _manualLyricCandidates
            ..clear()
            ..addAll({
              for (final entry in decoded.entries)
                if (entry.value is Map)
                  entry.key.toString(): LyricCandidate.fromJson(
                    asMap(entry.value),
                  ),
            });
        }
      } catch (_) {}
    }
    _volNormService.enabled = volumeNormalizationEnabled;
    _volNormService.referenceLufs = volumeNormalizationRefLufs;
    final dlSettingsRaw = prefs.getString(_desktopLyricsSettingsKey);
    if (dlSettingsRaw != null && dlSettingsRaw.isNotEmpty) {
      try {
        final map = jsonDecode(dlSettingsRaw);
        if (map is Map<String, dynamic>) {
          desktopLyricsSettings = DesktopLyricsSettings.fromMap(map);
        }
      } catch (_) {}
    }
    unawaited(audioPlayer.setSpeed(playbackSpeed));
    if (desktopLyricsEnabled) {
      unawaited(_desktopLyrics.updateSettings(desktopLyricsSettings));
    }
    unawaited(_refreshEqualizerConfig());
    unawaited(_applyEqualizer());
    unawaited(_applyBassBoost());
    notifyListeners();
  }

  List<int> _restoreEqualizerLevels(String? raw) {
    if (raw == null || raw.isEmpty) {
      return List<int>.of(_defaultEqualizerLevels);
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        final levels = decoded
            .whereType<num>()
            .map((value) => value.round())
            .toList();
        if (levels.isNotEmpty) {
          return _levelsForBandCount(levels, _defaultEqualizerLevels.length);
        }
      }
    } catch (_) {}
    return List<int>.of(_defaultEqualizerLevels);
  }

  Future<void> _persistEqualizer() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_equalizerEnabledSettingKey, equalizerEnabled);
    await prefs.setString(_equalizerPresetSettingKey, equalizerPresetName);
    await prefs.setString(
      _equalizerLevelsSettingKey,
      jsonEncode(equalizerLevels),
    );
  }

  Future<void> _refreshEqualizerConfig() async {
    if (!isAudioEffectsSupported) {
      return;
    }
    final config = await _audioEffects.equalizerConfig(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
    );
    if (config == null || config.bands.isEmpty) {
      return;
    }
    equalizerConfig = config;
    if (equalizerLevels.length != config.bands.length) {
      equalizerLevels = _levelsForBandCount(
        equalizerLevels,
        config.bands.length,
      );
      unawaited(_persistEqualizer());
    }
    notifyListeners();
  }

  Future<void> _applyEqualizer() async {
    if (!isAudioEffectsSupported) {
      return;
    }
    await _audioEffects.configureEqualizer(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: equalizerEnabled,
      levels: equalizerLevels,
    );
  }

  Future<void> _applyBassBoost() async {
    if (!isBassBoostSupported) {
      return;
    }

    await _audioEffects.configureBassBoost(
      audioSessionId:
          _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
      enabled: bassBoostEnabled,
      strength: bassBoostStrength,
    );
  }

  bool get _canAdvanceListening =>
      isPlaying &&
      !isBuffering &&
      !isPreparing &&
      !isStalled &&
      !_isSeeking &&
      !_isScrubbing &&
      currentSong != null &&
      _ownsPlaybackWindow;

  // ===== 私人 FM / 红心电台 =====

  /// 有已提交曲目时，系统媒体控制才进入 FM 路径。
  bool get isPersonalFmActive => _fmCurrent != null;

  PersonalFmSession? get personalFmSession => _fmSession;

  PersonalFmTrack? get personalFmCurrentTrack => _fmCurrent;

  bool get personalFmCurrentDisliked => _fmDislikedCurrent;

  List<PersonalFmSelection> get personalFmQueueEntries => _fmQueueEntries;

  Iterable<PersonalFmSelection> get personalFmCandidates sync* {
    final session = _fmSession;
    if (session == null || !_isFmOwnerCurrent(session)) return;
    for (final track in session.candidates) {
      if (_hasFmInsert(track)) continue;
      yield (
        session: session,
        track: track,
        source: PersonalFmTrackSource.candidate,
      );
    }
  }

  Iterable<PersonalFmSelection> get personalFmHistory sync* {
    final session = _fmSession;
    if (session == null || !_isFmOwnerCurrent(session)) return;
    for (final track in session.previousTracks) {
      yield (
        session: session,
        track: track,
        source: PersonalFmTrackSource.history,
      );
    }
  }

  PersonalFmSelection? get personalFmCurrentSelection =>
      _fmQueueEntries.where((entry) => entry.source == null).firstOrNull;

  bool _isFmOwnerCurrent(PersonalFmSession session) =>
      session.isOwnerCurrent?.call() ?? true;

  bool _isValidFmPending(PersonalFmSelection pending) {
    final session = pending.session;
    if (!identical(session, _fmSession) || !_isFmOwnerCurrent(session)) {
      return false;
    }
    return switch (pending.source) {
      null => identical(pending.track, _fmCurrent),
      PersonalFmTrackSource.manual => _fmInserts.contains(pending.track),
      PersonalFmTrackSource.candidate || PersonalFmTrackSource.restored =>
        !_hasFmInsert(pending.track) &&
            session.containsUpcoming(pending.track, pending.source!),
      final source => session.containsUpcoming(pending.track, source),
    };
  }

  bool _isNextSourceCurrent(PersonalFmSelection? fm, int revision) => fm == null
      ? !isPersonalFmActive && revision == _queueRevision
      : _isValidFmPending(fm) && fm == _peekFmNext();

  Iterable<PersonalFmSelection> _fmQueuedNext() sync* {
    final session = _fmSession;
    if (session == null || !_isFmOwnerCurrent(session)) return;
    for (final manual in _fmInserts) {
      yield (
        session: session,
        track: manual,
        source: PersonalFmTrackSource.manual,
      );
    }
    for (final track in session.forwardTracks) {
      if (_hasFmInsert(track)) continue;
      yield (
        session: session,
        track: track,
        source: PersonalFmTrackSource.restored,
      );
    }
  }

  Iterable<PersonalFmSelection> _fmUpcoming() sync* {
    yield* _fmQueuedNext();
    yield* personalFmCandidates;
  }

  Iterable<Song> get upcomingPersonalFmSongs =>
      upcomingPersonalFmEntries.map((item) => item.song);

  Iterable<PersonalFmUpcomingItem> get upcomingPersonalFmEntries sync* {
    for (final selection in _fmUpcoming()) {
      yield PersonalFmUpcomingItem(
        song: selection.track.song,
        isManual: selection.source == PersonalFmTrackSource.manual,
        isFromHistory: selection.source == PersonalFmTrackSource.restored,
        selection: selection,
      );
    }
  }

  void _syncPersonalFmQueue() {
    final session = _fmSession;
    final current = _fmCurrent;
    if (session == null || current == null) return;
    final next = personalFmHistory.toList();
    final index = next.length;
    final currentEntry = (
      session: session,
      track: current,
      source: null as PersonalFmTrackSource?,
    );
    final currentChanged = personalFmCurrentSelection != currentEntry;
    next.add(currentEntry);
    next.addAll(_fmQueuedNext());
    if (!listEquals(next, _fmQueueEntries) ||
        !identical(queue.elementAtOrNull(index), current.song)) {
      _fmQueueEntries = List.unmodifiable(next);
      queue = List.unmodifiable(next.map((entry) => entry.track.song));
      ++_queueRevision;
    }
    _committedQueueIndex = index;
    final following =
        next.elementAtOrNull(index + 1) ?? personalFmCandidates.firstOrNull;
    final nextChanged = _fmMediaNext != following;
    _fmMediaNext = following;
    if (nextChanged) _clearPreparedNext();
    if (currentChanged || nextChanged) {
      _publishPersonalFmMediaQueue();
    }
  }

  void _publishPersonalFmMediaQueue() {
    unawaited(
      _audioHandler.setSongQueue(
        queueSongs: [
          _fmCurrent!.song,
          if (_fmMediaNext case final next?) next.track.song,
        ],
        queueIndex: 0,
      ),
    );
  }

  void _onFmSessionChanged() {
    if (_fmCommitting) return;
    _syncPersonalFmQueue();
    notifyListeners();
  }

  void _replenishPersonalFm() {
    final session = _fmSession;
    if (!isPersonalFmActive || session == null) return;
    unawaited(
      session.replenishWhilePlaying(
        () =>
            !_disposed &&
            identical(_fmSession, session) &&
            audioPlayer.playing &&
            !isPreparing &&
            !_fmCompleted &&
            !_sleepFinishCurrentSong,
      ),
    );
  }

  bool appendPersonalFmSong(Song song) =>
      isPersonalFmActive && _insertPersonalFmSong(song, next: false);

  bool _hasFmInsert(PersonalFmTrack track) => _fmInserts.any(track.matches);

  bool _insertPersonalFmSong(Song song, {required bool next}) {
    final track = PersonalFmTrack(song: song, isRecommendation: false);
    if (track.matches(_fmCurrent!) ||
        _songKey(song) == _songKey(_fmCurrent!.song)) {
      return false;
    }
    final index = _fmInserts.indexWhere(track.matches);
    if (index < 0 && _fmInserts.length >= maxPersonalFmInserts) return false;
    final entry = index < 0 ? track : _fmInserts.removeAt(index);
    _fmInserts.insert(next ? 0 : _fmInserts.length, entry);
    _syncPersonalFmQueue();
    notifyListeners();
    return true;
  }

  PersonalFmSession _fmSessionFor(String ownerKey) {
    final existing = _fmSession;
    if (existing != null) {
      if (existing.ownerKey == ownerKey && _isFmOwnerCurrent(existing)) {
        return existing;
      }
      unawaited(_invalidatePersonalFm());
    }
    final sourceRevision = AppConfig.apiSourceRevision.value;
    final accountRevision = _api.personalFmAccountRevision.value;
    return _fmSession = PersonalFmSession(
      api,
      ownerKey: ownerKey,
      launchId: DateTime.now().microsecondsSinceEpoch.toString(),
      isOwnerCurrent: () =>
          !_disposed &&
          AppConfig.apiSourceRevision.value == sourceRevision &&
          _api.personalFmAccountRevision.value == accountRevision,
    )..addListener(_onFmSessionChanged);
  }

  Future<PersonalFmStartOutcome> preparePersonalFm({
    required String ownerKey,
    bool retry = false,
  }) async {
    if (_disposed) return PersonalFmStartOutcome.cancelled;
    final session = _fmSessionFor(ownerKey);
    // Publish the session before the request so the page can show loading.
    notifyListeners();
    final ok = retry
        ? await session.retryRecommendations()
        : await session.ensureRecommendations(reason: 'radio_page');
    if (_disposed ||
        !identical(_fmSession, session) ||
        !_isFmOwnerCurrent(session)) {
      return PersonalFmStartOutcome.cancelled;
    }
    if (ok) return PersonalFmStartOutcome.started;
    return session.lastError == null
        ? PersonalFmStartOutcome.empty
        : PersonalFmStartOutcome.failed;
  }

  Future<void> playPersonalFmSong(PersonalFmSelection selection) {
    if (_disposed || !_isValidFmPending(selection)) {
      if (!_disposed) notifyListeners();
      return Future<void>.value();
    }
    if (selection.source == null) {
      // A repeated tap on the current FM track keeps its place.
      return isPlaying || isPreparing ? Future<void>.value() : togglePlay();
    }
    if (_fmSelectionLoading == selection &&
        _fmSelectionSerial == _loadSerial &&
        isPreparing) {
      return _fmSelectionLoad!;
    }
    final completion = Completer<void>();
    final load = completion.future;
    _fmSelectionLoading = selection;
    _fmSelectionLoad = load;
    _fmSelectionSerial = _loadSerial + 1;
    completion.complete(
      _playSong(
        selection.track.song,
        fm: selection,
        reason: 'personal_fm_select',
      ),
    );
    return load.whenComplete(() {
      if (identical(_fmSelectionLoad, load)) {
        _fmSelectionLoading = null;
        _fmSelectionLoad = null;
        _fmSelectionSerial = null;
      }
    });
  }

  void removePersonalFmSong(PersonalFmSelection selection) {
    final source = selection.source;
    if (source == null ||
        source == PersonalFmTrackSource.history ||
        !_isValidFmPending(selection)) {
      return;
    }
    if (source == PersonalFmTrackSource.manual) {
      _fmInserts.remove(selection.track);
      _syncPersonalFmQueue();
      notifyListeners();
    } else {
      selection.session.removeUpcoming(selection.track, source);
      if (source == PersonalFmTrackSource.candidate) _replenishPersonalFm();
    }
  }

  Future<PersonalFmStartOutcome> startPersonalFm({
    required String ownerKey,
  }) async {
    if (_disposed) return PersonalFmStartOutcome.cancelled;
    final currentSession = _fmSession;
    if (isPersonalFmActive &&
        currentSession?.ownerKey == ownerKey &&
        _isFmOwnerCurrent(currentSession!)) {
      if (_fmCompleted) {
        await next();
      } else if (!audioPlayer.playing) {
        await togglePlay();
      }
      return PersonalFmStartOutcome.started;
    }
    final generation = ++_playRequestGeneration;
    final outcome = await preparePersonalFm(ownerKey: ownerKey);
    if (_disposed || generation != _playRequestGeneration) {
      return PersonalFmStartOutcome.cancelled;
    }
    if (outcome != PersonalFmStartOutcome.started) return outcome;
    final first = _fmUpcoming().firstOrNull;
    if (first == null) return PersonalFmStartOutcome.empty;
    await playPersonalFmSong(first);
    if (_disposed ||
        !identical(_fmSession, first.session) ||
        _playRequestGeneration != generation + 1) {
      return PersonalFmStartOutcome.cancelled;
    }
    return isPersonalFmActive
        ? PersonalFmStartOutcome.started
        : PersonalFmStartOutcome.failed;
  }

  Future<void> stopPersonalFm() async {
    final session = _fmSession;
    if (session == null) return;
    _departFmTrack(session, finalDeparture: true);
    await _invalidatePersonalFm(finishFeedback: true);
  }

  Future<void> dislikePersonalFmCurrent() async {
    final session = _fmSession;
    if (_fmCurrent?.isRecommendation != true ||
        session == null ||
        _fmDislikedCurrent) {
      return;
    }
    _fmDislikedCurrent = true;
    session.dislikeCurrent();
    notifyListeners();
    await next();
  }

  void _clearPersonalFm({bool finishFeedback = false}) {
    if (finishFeedback) _fmSession?.allowPendingFeedbackToFinish();
    _fmSession?.removeListener(_onFmSessionChanged);
    _fmSession?.dispose();
    _fmSession = null;
    _fmCurrent = null;
    _fmEntry = null;
    _fmDislikedCurrent = false;
    _fmInserts.clear();
    _fmQueueEntries = const [];
    _fmMediaNext = null;
    _fmCompleted = false;
  }

  Future<void> _invalidatePersonalFm({bool finishFeedback = false}) async {
    if (_fmSession == null) return;
    final active = isPersonalFmActive;
    _clearPersonalFm(finishFeedback: finishFeedback);
    if (active) {
      final current = currentSong;
      if (current != null) unawaited(updateQueueContext([current]));
      _clearPreparedNext();
      await _dropArmedNext();
    }
    if (!_disposed) notifyListeners();
  }

  void _onFmOwnerChanged() {
    final session = _fmSession;
    if (session != null && !_isFmOwnerCurrent(session)) {
      unawaited(_invalidatePersonalFm());
    }
  }

  void _beginListeningSession(Song song, {bool settle = true}) {
    if (settle) _settleListeningSession();
    _listeningSong = song;
    _listeningCanReport = cloudSongId(song) != null;
    _listeningStartedAt = DateTime.now();
    _listeningTracker = ListeningSessionTracker();
  }

  void _breakListeningContinuity() {
    _listeningTracker?.restartAt(
      ListeningSample(
        position: audioPlayer.position,
        elapsed: _transitionClock.elapsed,
        canAdvance: _canAdvanceListening,
        speed: playbackSpeed,
      ),
    );
  }

  void _sampleListening(Duration position, {required bool canAdvance}) {
    final tracker = _listeningTracker;
    if (tracker == null) return;
    tracker.expireIfOlderThan(_transitionClock.elapsed);
    if (!canAdvance) {
      tracker.breakContinuity();
      return;
    }
    final verified = tracker.add(
      ListeningSample(
        position: position,
        elapsed: _transitionClock.elapsed,
        canAdvance: canAdvance,
        speed: playbackSpeed,
      ),
    );
    if (verified <= Duration.zero) return;

    if (isPersonalFmActive) _fmSession?.addListeningTime(verified);
    unawaited(_statsService.addListenTime(verified));
    if (_listeningCanReport && addListeningTimeEnabled) {
      cloudPlaybackSync?.enqueueGradeTime(verified);
    }
  }

  void _maybeSyncCloudListening() {
    final sync = cloudPlaybackSync;
    if (sync == null || (!addListeningTimeEnabled && !sync.historyEnabled)) {
      return;
    }
    unawaited(sync.maybeSync());
  }

  void _settleListeningSession() {
    final tracker = _listeningTracker;
    if (tracker == null) return;
    tracker.breakContinuity();
    final song = _listeningSong;
    final startedAt = _listeningStartedAt;
    _listeningTracker = null;
    _listeningSong = null;
    _listeningStartedAt = null;
    if (tracker.qualified && song != null) {
      unawaited(_statsService.recordPlay(song));
      unawaited(
        cloudPlaybackSync?.enqueueHistory(
          song,
          playedAt: startedAt ?? DateTime.now(),
        ),
      );
    }
  }

  PersonalFmSelection? _peekFmNext() =>
      isPersonalFmActive ? _fmUpcoming().firstOrNull : null;

  Future<void> _advancePersonalFm(
    int generation, {
    required bool natural,
  }) async {
    final session = _fmSession!;
    final entry = currentEntryId;
    bool ownsAdvance(int request) =>
        !_disposed &&
        identical(_fmSession, session) &&
        _isFmOwnerCurrent(session) &&
        currentEntryId == entry &&
        _playRequestGeneration == request;

    var fm = _peekFmNext();
    if (fm == null) {
      if (_fmCompleted || _fmDislikedCurrent) {
        _departFmTrack(session);
      }
      await session.ensureNextTrack();
      if (!ownsAdvance(generation)) return;
      fm = _peekFmNext();
    }
    if (fm == null) {
      if (_fmCompleted || _fmDislikedCurrent) await _audioHandler.pause();
      return;
    }

    var request = generation;
    for (var attempt = 0; attempt < 2 && fm != null; attempt++) {
      PlaybackFailure? failure;
      final target = fm;
      await _playSong(
        target.track.song,
        fm: target,
        fmNatural: natural,
        reason: natural ? 'native_completed' : 'manual_next',
        onFailure: (value) => failure = value,
      );
      request++;
      if (!_isValidFmPending(target) || _playRequestGeneration != request) {
        return;
      }
      if (!natural ||
          failure != PlaybackFailure.resolveEmpty ||
          target.source != PersonalFmTrackSource.candidate) {
        break;
      }
      session.removeUpcoming(
        target.track,
        target.source!,
        userInitiated: false,
      );
      fm = _peekFmNext();
    }
    if (_playRequestGeneration != request || !identical(_fmSession, session)) {
      return;
    }
    if (_fmCompleted || _fmDislikedCurrent) {
      if (natural) autoAdvanceFailures++;
      _departFmTrack(session);
      await _audioHandler.pause();
    }
  }

  Future<void> retryPersonalFm() async {
    final session = _fmSession;
    if (session == null) return;
    await preparePersonalFm(ownerKey: session.ownerKey, retry: true);
  }

  void _commitFmTrack(PersonalFmSelection fm, {required bool natural}) {
    final session = fm.session;
    final source = fm.source!;
    _fmCommitting = true;
    try {
      if (source == PersonalFmTrackSource.manual) _fmInserts.remove(fm.track);
      session.commit(fm.track, source);
      _departFmTrack(session, natural: natural);
      _fmCurrent = fm.track;
      _fmEntry = fm.track.isRecommendation ? currentEntryId : null;
      _fmDislikedCurrent = false;
      _fmCompleted = false;
    } finally {
      _fmCommitting = false;
    }
  }

  void _departFmTrack(
    PersonalFmSession session, {
    bool natural = false,
    bool finalDeparture = false,
  }) {
    final track = _fmCurrent;
    if (track == null || _fmEntry == null) return;
    _fmEntry = null;
    final completed = natural || _fmCompleted;
    final seconds = completed && duration > Duration.zero
        ? duration.inSeconds
        : (_replacementCheckpoint?.position ?? position).inSeconds;
    unawaited(
      session.reportDeparture(
        track,
        action: _fmDislikedCurrent
            ? PersonalFmAction.garbage
            : PersonalFmAction.play,
        playtimeSeconds: seconds,
        isOverplay: completed && !_fmDislikedCurrent,
        finalDeparture: finalDeparture,
      ),
    );
  }

  Future<Song?> _nextSong() async {
    final entry = currentEntryId;
    final generation = _playRequestGeneration;
    final revision = _queueRevision;
    if (playbackMode == PlaybackMode.shuffle) {
      await _queueExpansionFuture;
      if (_disposed ||
          entry != currentEntryId ||
          generation != _playRequestGeneration ||
          revision != _queueRevision) {
        return null;
      }
    }
    if (queue.isEmpty) {
      return currentSong;
    }

    final index = currentIndex;
    if (playbackMode == PlaybackMode.shuffle) {
      if (queue.length == 1) return queue.first;

      final context = '$currentEntryId:$_queueRevision';
      if (_shuffleContext == context &&
          _shuffleNext != null &&
          queue.contains(_shuffleNext)) {
        return _shuffleNext;
      }
      var nextIndex = _random.nextInt(queue.length);
      if (index >= 0) {
        while (nextIndex == index) {
          nextIndex = _random.nextInt(queue.length);
        }
      }
      _shuffleContext = context;
      _shuffleNext = queue[nextIndex];
      return _shuffleNext;
    }

    if (index >= 0 && index < queue.length - 1) {
      return queue[index + 1];
    }

    return queue.first;
  }

  @override
  void dispose() {
    _api.personalFmAccountRevision.removeListener(_onFmOwnerChanged);
    AppConfig.apiSourceRevision.removeListener(_onFmOwnerChanged);
    _disposed = true;
    _clearPersonalFm();
    ++_volumeNormApplySerial;
    _volNormService.invalidatePending();
    _settleListeningSession();
    unawaited(flushPersistence());
    _cancelPendingPlaybackCache();
    _autoResumeTimer?.cancel();
    _sessionSaveTimer?.cancel();
    _sleepTimer?.cancel();
    _positionSub.cancel();
    _playbackEventSub.cancel();
    _stateSub.cancel();
    _androidAudioSessionSub.cancel();
    _interruptionSub?.cancel();
    _becomingNoisySub?.cancel();
    _devicesChangedSub?.cancel();
    _playlistSequenceSub?.cancel();
    _boundarySub?.cancel();
    _playerErrorSub?.cancel();
    unawaited(_volNormService.dispose());
    unawaited(
      _audioEffects.configureEqualizer(
        audioSessionId:
            _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
        enabled: false,
        levels: equalizerLevels,
      ),
    );
    unawaited(
      _audioEffects.configureBassBoost(
        audioSessionId:
            _androidAudioSessionId ?? audioPlayer.androidAudioSessionId,
        enabled: false,
        strength: bassBoostStrength,
      ),
    );
    _audioHandler.detachTransportControls();
    _desktopLyrics.setVisibilityChangedHandler(null);
    positionListenable.dispose();
    sleepTimerRemainingListenable.dispose();
    sleepTimerUiListenable.dispose();
    unawaited(_audioHandler.close());
    unawaited(_desktopLyrics.hide());
    super.dispose();
  }

  void _setPositionBase(Duration value, {required bool playing}) {
    position = _clampPosition(value);
    if (positionListenable.value != position) {
      positionListenable.value = position;
    }
    _positionClock
      ..stop()
      ..reset();
    if (playing &&
        !isBuffering &&
        audioPlayer.processingState == ProcessingState.ready) {
      _positionClock.start();
    }
  }

  Duration _clampPosition(Duration value) {
    if (value < Duration.zero) {
      return Duration.zero;
    }
    if (duration > Duration.zero && value > duration) {
      return duration;
    }
    return value;
  }

  List<int> _levelsForBandCount(List<int> source, int count) {
    if (count <= 0) {
      return const [];
    }
    if (source.length == count) {
      return List<int>.of(source);
    }
    if (source.length == 1) {
      return List<int>.filled(count, source.first);
    }

    return [
      for (var index = 0; index < count; index++)
        source[((index / math.max(1, count - 1)) * (source.length - 1))
            .round()],
    ];
  }
}

/// 预解析下一曲时后端没有返回可用地址。
///
/// 必须走异常而不是 `return`：预解析的失败冷却只在 `catch` 里设置，
/// 直接 `return` 会让窗口内的每个 position 刻度都重新发起一次网络请求。
class _PrefetchUnavailable implements Exception {
  const _PrefetchUnavailable();

  @override
  String toString() => '预解析没有可播放地址';
}
