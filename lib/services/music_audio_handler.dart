import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart';

import '../models/music_models.dart';
import 'audio_focus_gate.dart';
import 'playlist_mutation_serializer.dart';
import 'shared_playback_source.dart';

class MusicAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler {
  static const _queueWindowRadius = 25;
  static const _maxPositionDrift = Duration(milliseconds: 500);
  static const _bufferPublishStep = Duration(seconds: 30);
  static const _playControls = <MediaControl>[
    MediaControl.skipToPrevious,
    MediaControl.pause,
    MediaControl.skipToNext,
  ];
  static const _pauseControls = <MediaControl>[
    MediaControl.skipToPrevious,
    MediaControl.play,
    MediaControl.skipToNext,
  ];
  static const _systemActions = <MediaAction>{
    MediaAction.seek,
    MediaAction.seekBackward,
    MediaAction.seekForward,
  };
  static const _compactActionIndices = <int>[0, 1, 2];
  static const _nativeProcessingStates =
      <ProcessingState, AudioProcessingState>{
        ProcessingState.idle: AudioProcessingState.idle,
        ProcessingState.loading: AudioProcessingState.loading,
        ProcessingState.buffering: AudioProcessingState.buffering,
        ProcessingState.ready: AudioProcessingState.ready,
        ProcessingState.completed: AudioProcessingState.completed,
      };

  MusicAudioHandler({AudioPlayer? audioPlayer})
    : audioPlayer =
          audioPlayer ??
          AudioPlayer(
            handleInterruptions: false,
            handleAudioSessionActivation: false,
          ) {
    // PlayerEvent keeps playing and processingState in the same snapshot, but
    // native position/buffer polling must not wake the media session.
    _lastSpeed = this.audioPlayer.speed;
    _playerEventSub = this.audioPlayer.playerEventStream.listen(
      _publishPlaybackState,
    );
    _speedSub = this.audioPlayer.speedStream.listen(_publishSpeedChange);
    _discontinuitySub = this.audioPlayer.positionDiscontinuityStream
        .where(
          (event) => event.reason != PositionDiscontinuityReason.autoAdvance,
        )
        .listen(_publishSeekChange);
  }

  late final StreamSubscription<PlayerEvent> _playerEventSub;
  late final StreamSubscription<double> _speedSub;
  late final StreamSubscription<PositionDiscontinuity> _discontinuitySub;

  // 关闭 just_audio 内置打断处理：其暂停/恢复/降音音量策略与
  // PlayerController 的打断设置（阻止打断/自动恢复）相互冲突，
  // 改由控制器在 interruptionEventStream 中统一实现完整策略。
  // 激活也由服务统一管理，不能依赖 just_audio.play 的 playing 短路入口。
  final AudioPlayer audioPlayer;
  final AudioFocusGate _focus = AudioFocusGate(
    resetBeforeAcquire:
        !kIsWeb && defaultTargetPlatform == TargetPlatform.android,
    setActive: (active) async =>
        (await AudioSession.instance).setActive(active),
  );
  int _transportGeneration = 0;
  void Function(bool playing)? onPlaybackIntent;

  void invalidatePendingPlay() {
    ++_transportGeneration;
    _focus.invalidate();
  }

  Future<void> Function()? _onNext;
  Future<void> Function()? _onPrevious;
  Future<void> Function(Duration)? _onSeek;
  Future<void>? Function()? _onResumeCompleted;
  int _queueIndex = 0;

  void attachTransportControls({
    required Future<void> Function() onNext,
    required Future<void> Function() onPrevious,
    Future<void> Function(Duration)? onSeek,
    Future<void>? Function()? onResumeCompleted,
  }) {
    _onNext = onNext;
    _onPrevious = onPrevious;
    _onSeek = onSeek;
    _onResumeCompleted = onResumeCompleted;
  }

  void detachTransportControls() {
    _onNext = null;
    _onPrevious = null;
    _onSeek = null;
    _onResumeCompleted = null;
    onPlaybackIntent = null;
  }

  /// 播放列表变更串行链。
  ///
  /// **为什么必须有**：`dropArmedNext` / `promoteArmedNext` 的长度守卫读的是
  /// `sequenceState`，而 just_audio 的 `removeAt` 只在**自己的**锁内做
  /// `children.removeAt(index)`。若这两步之间有一次 `loadSong` →
  /// `setAudioSources([单个])` 抢先完成，`removeAt(0)` 就会作用在**刚加载的
  /// 唯一音源**上，把播放列表清空——比残留第三子源更严重：控制器随后
  /// `_activePlaylistSource = promoted`，`_ownsLoadedSource` 与
  /// `_ownsPlaybackWindow` 将永远为 false，进度条与歌词冻结到下一次加载。
  ///
  /// 这里把「检查长度 + 移除」整体放进同一条链，使其对其它变更原子。
  /// 逻辑本身在 [PlaylistMutationSerializer] 中，便于单测覆盖。
  final _playlistMutations = PlaylistMutationSerializer();

  final _streams = <SharedPlaybackSource>{};

  Future<T> _serializePlaylist<T>(Future<T> Function() action) =>
      _playlistMutations.run(() async {
        try {
          return await action();
        } finally {
          final retained = audioPlayer.sequenceState.sequence;
          for (final stream in _streams.toList()) {
            if (!retained.contains(stream)) {
              _streams.remove(stream);
              stream.release();
            }
          }
        }
      });

  AudioSource _audioSourceFor(Song song, String url) {
    if (Platform.isAndroid &&
        (url.startsWith('http://') || url.startsWith('https://'))) {
      final source = SharedPlaybackSource(Uri.parse(url), tag: song);
      _streams.add(source);
      return source;
    }
    if (url.startsWith('http://') ||
        url.startsWith('https://') ||
        url.startsWith('content://')) {
      return AudioSource.uri(Uri.parse(url), tag: song);
    }
    return AudioSource.file(url, tag: song);
  }

  /// 暂停与音源替换属于同一临界区：两者之间没有业务逻辑，
  /// 因此不存在“已暂停但没有新条目”的可被取代窗口。
  Future<void> loadSong({
    required Song song,
    required String url,
    required List<Song> queueSongs,
    required int queueIndex,
    Duration start = Duration.zero,
    int? loadSerial,
  }) async {
    debugPrint(
      '[KA Music][transition] event=pause_for_load serial=$loadSerial '
      'startMs=${start.inMilliseconds}',
    );
    // setAudioSources 在 playing=true 时会自行出声；加载前暂停，等焦点批准后再播。
    await pauseForInterruption();
    // Stable mode: replace at the paused load boundary, never mutate a live
    // playlist. Media metadata is published by the controller's commit only.
    // 串行化：与 drop/promote 的长度守卫+移除构成原子区，避免把刚加载的
    // 唯一音源误删（见 _serializePlaylist）。
    await _serializePlaylist(() async {
      final source = _audioSourceFor(song, url);
      final position = start > Duration.zero ? start : null;
      try {
        await audioPlayer.setAudioSources([source], initialPosition: position);
      } catch (_) {
        if (source is! SharedPlaybackSource) rethrow;
        await audioPlayer.setAudioSources([
          AudioSource.uri(source.uri, tag: song),
        ], initialPosition: position);
      }
    });
  }

  Song? _committedSong;
  Duration? _decodedDuration;

  /// 以正式提交为准，原生无缝切歌、同曲重播都可能没有播放状态变化。
  void setCurrentMediaItem(Song song) {
    final snapshot = audioPlayer.playerEvent;
    _committedSong = song;
    _decodedDuration = _positiveDuration(snapshot.playbackEvent.duration);
    mediaItem.add(_mediaItemFor(song));
    _publishPlaybackState(snapshot, newEntry: true);
  }

  Duration? _positiveDuration(Duration? value) =>
      value != null && value > Duration.zero ? value : null;

  void _syncDecodedDuration(PlaybackEvent event) {
    final song = _committedSong;
    final duration = _positiveDuration(event.duration);
    if (song == null ||
        duration == null ||
        duration == _decodedDuration ||
        !identical(event, audioPlayer.playerEvent.playbackEvent) ||
        !identical(audioPlayer.sequenceState.currentSource?.tag, song)) {
      return;
    }
    _decodedDuration = duration;
    if (mediaItem.value?.duration != duration) {
      mediaItem.add(_mediaItemFor(song));
    }
  }

  // ===== 无缝播放（原生边界交接） =====
  //
  // 与「预加载歌曲」的分工：预加载只解析 URL（纯缓存），这里把已解析的下一曲
  // 追加为**第二个原生子源**，由原生播放器在音频线程内完成过界，从而省掉
  // 「pause → setAudioSources([单个]) → play」这一必然产生可听间隙的替换。
  //
  // 注意：`useLazyPreparation` 保持 just_audio 默认值 `true`（构造期参数，
  // 见 `AudioPlayer` 构造）。默认值下平台**被允许**推迟准备追加的子源，
  // 因此「追加」不保证下一曲已预缓冲；接缝是否真无缝必须实机测量
  // （`AudioTrack` start/stop 时间戳）。本层只保证状态机正确、不产生子源泄漏。

  /// 原生过界信号。只转发 [PositionDiscontinuityReason.autoAdvance]：
  /// `seek` 由 just_audio 在每次 seek 时直接发出，与本功能无关。
  ///
  /// 该流是 `PublishSubject(sync: true)` 且内部用 `pairwise()` 比较，
  /// **第一个事件会被吞掉**，订阅必须尽早建立并常驻。
  Stream<PositionDiscontinuity> get boundaryStream =>
      audioPlayer.positionDiscontinuityStream.where(
        (event) => event.reason == PositionDiscontinuityReason.autoAdvance,
      );

  /// 把 [song] 追加为第二个子源（武装）。不提交任何业务状态。
  ///
  /// 仅允许在单子源时调用：`addAudioSource` 无去重、无重复防护，重复调用
  /// 会产生第 3 个子源。
  Future<void> armNextSource({required Song song, required String url}) async {
    await _serializePlaylist(() async {
      if (audioPlayer.sequenceState.sequence.length != 1) {
        throw StateError('armNextSource 要求当前为单子源');
      }
      await audioPlayer.addAudioSource(_audioSourceFor(song, url));
    });
  }

  /// 解除武装：移除已追加的第二个子源。
  ///
  /// 只在恰好 2 个子源时移除 index 1；其余情况视为无武装并静默返回，
  /// 绝不误删正在播放的唯一音源。
  Future<void> dropArmedNext() async {
    await _serializePlaylist(() async {
      if (audioPlayer.sequenceState.sequence.length != 2) return;
      await audioPlayer.removeAudioSourceAt(1);
    });
  }

  /// 过界后提升：移除 index 0（已播完的上一曲），回到单子源。
  ///
  /// 返回移除后的当前原生音源，供控制器重建 `_activePlaylistSource`。
  ///
  /// **必须在边界事件处理之后调用**：`removeAt` 会先广播缩短后的 sequence
  /// 再调原生（`just_audio.dart:3094-3100`），提前移除会让晚到的边界事件
  /// 因 `currentIndex` 越界而解析出 null 源、被静默丢弃。
  ///
  /// 长度检查与移除必须同处 [_serializePlaylist] 内：否则一次并发的
  /// `setAudioSources` 会让 `removeAt(0)` 删掉刚加载的唯一音源，把播放列表
  /// 清空（比残留第三子源更严重，见 [_serializePlaylist]）。
  Future<IndexedAudioSource?> promoteArmedNext() async {
    return _serializePlaylist(() async {
      if (audioPlayer.sequenceState.sequence.length != 2) return null;
      await audioPlayer.removeAudioSourceAt(0);
      return audioPlayer.sequenceState.currentSource;
    });
  }

  @override
  Future<void> updateQueue(List<MediaItem> queue) async {
    this.queue.add(queue);
  }

  bool _lastPlaying = false;
  AudioProcessingState _lastProcessingState = AudioProcessingState.idle;
  int _lastBufferBucket = 0;
  double _lastSpeed = 1;
  DateTime _lastPositionTime = DateTime.fromMillisecondsSinceEpoch(0);
  Duration _lastPosition = Duration.zero;
  PlaybackState? _lastPublished;

  PlaybackState _playbackState(
    bool playing,
    AudioProcessingState processingState,
    Duration updatePosition,
    DateTime updateTime,
    int bufferBucket,
    double speed,
  ) {
    return PlaybackState(
      controls: playing ? _playControls : _pauseControls,
      systemActions: _systemActions,
      androidCompactActionIndices: _compactActionIndices,
      processingState: processingState,
      playing: playing,
      updatePosition: updatePosition,
      bufferedPosition: Duration(
        seconds: bufferBucket * _bufferPublishStep.inSeconds,
      ),
      speed: speed,
      updateTime: updateTime,
      queueIndex: _queueIndex,
    );
  }

  void _publishIfChanged(PlaybackState next) {
    if (next == _lastPublished) return;
    _lastPublished = next;
    playbackState.add(next);
  }

  void _publishQueueIndexChange() {
    if (_lastPublished == null) return;
    _publishIfChanged(
      _playbackState(
        _lastPlaying,
        _lastProcessingState,
        _lastPosition,
        _lastPositionTime,
        _lastBufferBucket,
        _lastSpeed,
      ),
    );
  }

  void _publishSpeedChange(double speed) {
    if (_lastPublished == null || speed == _lastSpeed) return;
    _lastSpeed = speed;
    _lastPosition = audioPlayer.position;
    _lastPositionTime = DateTime.now();
    _publishIfChanged(
      _playbackState(
        _lastPlaying,
        _lastProcessingState,
        _lastPosition,
        _lastPositionTime,
        _lastBufferBucket,
        speed,
      ),
    );
  }

  void _publishSeekChange(PositionDiscontinuity event) {
    _lastPosition = event.event.updatePosition;
    _lastPositionTime = event.event.updateTime;
    if (_lastPublished == null) return;
    _publishIfChanged(
      _playbackState(
        _lastPlaying,
        _lastProcessingState,
        _lastPosition,
        _lastPositionTime,
        _lastBufferBucket,
        _lastSpeed,
      ),
    );
  }

  // 在同一个原生采样时刻比较，避免事件传递耗时和倍速造成假偏差。
  bool _positionDrifted(PlaybackEvent event) {
    final elapsed = event.updateTime.difference(_lastPositionTime);
    final expected = _lastPlaying
        ? _lastPosition + elapsed * _lastSpeed
        : _lastPosition;
    return (event.updatePosition - expected).abs() > _maxPositionDrift;
  }

  void _publishPlaybackState(PlayerEvent event, {bool newEntry = false}) {
    if (!newEntry) _syncDecodedDuration(event.playbackEvent);
    final nativeState = event.playbackEvent.processingState;
    // idle tears down audio_service's media session and notification. A play
    // request can precede native loading/recovery; keep the service alive
    // until the player actually pauses or stops.
    final processingState = nativeState == ProcessingState.idle && event.playing
        ? AudioProcessingState.loading
        : _nativeProcessingStates[nativeState]!;
    final bufferBucket =
        event.playbackEvent.bufferedPosition.inSeconds ~/
        _bufferPublishStep.inSeconds;
    final continuous =
        !newEntry &&
        processingState == AudioProcessingState.ready &&
        _lastProcessingState == AudioProcessingState.ready &&
        event.playing == _lastPlaying &&
        _lastPublished != null &&
        audioPlayer.speed == _lastSpeed &&
        !_positionDrifted(event.playbackEvent);
    if (!continuous) {
      // A play/pause transition changes how audio_service projects the
      // baseline: while paused it returns updatePosition verbatim. The
      // player's projected position is the only value that keeps the
      // notification seek bar at the actual pause point.
      final usesProjectedPosition =
          _lastPublished != null &&
          (!event.playing ||
              !_lastPlaying ||
              nativeState == ProcessingState.completed);
      _lastPosition = usesProjectedPosition
          ? audioPlayer.position
          : event.playbackEvent.updatePosition;
      _lastPositionTime = usesProjectedPosition
          ? DateTime.now()
          : event.playbackEvent.updateTime;
    }
    _lastPlaying = event.playing;
    _lastProcessingState = processingState;
    _lastBufferBucket = bufferBucket;
    _lastSpeed = audioPlayer.speed;
    _publishIfChanged(
      _playbackState(
        event.playing,
        processingState,
        _lastPosition,
        _lastPositionTime,
        bufferBucket,
        _lastSpeed,
      ),
    );
  }

  Future<void> setSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    final window = _windowedQueue(queueSongs, queueIndex);
    _queueIndex = window.index;
    queue.add(window.songs.map(_mediaItemFor).toList(growable: false));
    _publishQueueIndexChange();
    if (currentSong != null) {
      mediaItem.add(_mediaItemFor(currentSong));
    }
  }

  /// Replace the service queue while a song is already playing.
  Future<void> replaceSongQueue({
    required List<Song> queueSongs,
    required int queueIndex,
    Song? currentSong,
  }) async {
    final window = _windowedQueue(queueSongs, queueIndex);
    _queueIndex = window.index;
    queue.add(window.songs.map(_mediaItemFor).toList(growable: false));
    _publishQueueIndexChange();
    if (currentSong != null) {
      mediaItem.add(_mediaItemFor(currentSong));
    }
  }

  @override
  Future<void> play() => _onResumeCompleted?.call() ?? _play(userIntent: true);

  Future<void> reclaimAudioFocus() => _play(userIntent: false);

  Future<void> _play({required bool userIntent}) async {
    if (userIntent) onPlaybackIntent?.call(true);
    final generation = ++_transportGeneration;
    try {
      // 先放弃旧请求，确保临时失焦后也真正向系统申请，而非 native return true。
      final granted = await _focus.acquire();
      if (generation != _transportGeneration) return;
      if (!granted) {
        await audioPlayer.pause();
        return;
      }
    } catch (error) {
      debugPrint('[KA Music][audio focus] activation failed: $error');
      if (generation == _transportGeneration) await audioPlayer.pause();
      return;
    }
    await audioPlayer.play();
  }

  @override
  Future<void> pause() async {
    onPlaybackIntent?.call(false);
    invalidatePendingPlay();
    final generation = _transportGeneration;
    await audioPlayer.pause();
    if (generation == _transportGeneration) await _releaseFocus();
  }

  /// 临时中断保留焦点请求，以便接收 GAIN；不清除控制器的待恢复标记。
  Future<void> pauseForInterruption() async {
    invalidatePendingPlay();
    await audioPlayer.pause();
  }

  Future<void> _releaseFocus() async {
    try {
      await _focus.release();
    } catch (error) {
      debugPrint('[KA Music][audio focus] deactivation failed: $error');
    }
  }

  @override
  Future<void> seek(Duration position) async {
    final onSeek = _onSeek;
    if (onSeek != null) {
      await onSeek(position);
    } else {
      await seekDirect(position);
    }
  }

  /// Controller-owned seeks (including load-position restore) avoid recursion.
  Future<void> seekDirect(Duration position) => audioPlayer.seek(position);

  @override
  Future<void> skipToNext() async {
    await _onNext?.call();
  }

  @override
  Future<void> skipToPrevious() async {
    await _onPrevious?.call();
  }

  @override
  Future<void> stop() async {
    onPlaybackIntent?.call(false);
    invalidatePendingPlay();
    final generation = _transportGeneration;
    _committedSong = null;
    _decodedDuration = null;
    await audioPlayer.stop();
    _publishPlaybackState(audioPlayer.playerEvent);
    if (generation == _transportGeneration) await _releaseFocus();
  }

  Future<void> close() async {
    invalidatePendingPlay();
    await _playerEventSub.cancel();
    await _speedSub.cancel();
    await _discontinuitySub.cancel();
    for (final source in _streams) {
      source.release();
    }
    _streams.clear();
    await audioPlayer.dispose();
    await _releaseFocus();
  }

  ({List<Song> songs, int index}) _windowedQueue(
    List<Song> songs,
    int queueIndex,
  ) {
    if (songs.isEmpty) return (songs: const [], index: 0);
    final current = queueIndex.clamp(0, songs.length - 1);
    final start = (current - _queueWindowRadius).clamp(0, songs.length);
    final end = (current + _queueWindowRadius + 1).clamp(start, songs.length);
    return (songs: songs.sublist(start, end), index: current - start);
  }

  MediaItem _mediaItemFor(Song song) {
    return MediaItem(
      id: song.hash.isEmpty ? song.id : song.hash,
      album: song.albumName,
      title: song.title,
      artist: song.artist,
      duration: identical(song, _committedSong)
          ? _decodedDuration ?? song.duration
          : song.duration,
      artUri: song.coverUrl == null ? null : Uri.tryParse(song.coverUrl!),
      extras: {'hash': song.hash, 'songId': song.id},
    );
  }
}
