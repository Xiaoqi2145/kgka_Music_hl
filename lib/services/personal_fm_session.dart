import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/personal_fm_models.dart';
import 'music_api.dart';
import 'personal_fm_history.dart';

/// 下一首歌来自哪里。决定回听栈与前进栈怎么移动。
enum PersonalFmTrackSource {
  /// 从待播候选池取出。
  candidate,

  /// 回听：从历史栈弹回。
  history,

  /// 再次前进：从「回听时暂存」的前进栈取回。
  restored,

  /// 用户临时插播，播完继续推荐。
  manual,
}

/// 一条待播来源。[isFromHistory] 为真表示它是回听后暂存的前进项，
/// 播完这一批就会重新消耗候选。
class PersonalFmUpcomingEntry {
  const PersonalFmUpcomingEntry({
    required this.track,
    required this.isFromHistory,
  });

  final PersonalFmTrack track;
  final bool isFromHistory;
}

/// 首播的三种结果，供页面区分空曲库与失败。
enum PersonalFmStartOutcome { started, empty, failed, cancelled }

/// 一次私人 FM 会话。
///
/// 职责边界：本类只管理**推荐数据与反馈**（候选、回听历史、去重、不喜欢、
/// 在途请求与同步状态），绝不触碰播放器。切歌、完成与媒体控制仍由
/// PlayerController 驱动，它按 [peekNext] / [ensureNextTrack] / [commit] 的
/// 次序把推荐接进既有播放状态机。
///
/// 预留在本类之外完成：调用方先取候选（不消耗），真正提交时才调用 [commit]。
/// 这样「预解析失败」「意图被新点播取代」都不会白掉一首歌。
class PersonalFmSession extends ChangeNotifier {
  PersonalFmSession(
    this._api, {
    required this.ownerKey,
    required this.launchId,
    this.isOwnerCurrent,
    DateTime Function()? now,
  }) : _history = PersonalFmHistory(ownerKey, now: now);

  final PersonalFmHistory _history;
  final _shown = <PersonalFmTrack>{};
  final _deferred = <PersonalFmTrack>[];

  final MusicApi _api;

  /// 会话归属：账号 + API 来源。变化时必须整体作废，避免迟到响应污染新账号。
  final String ownerKey;
  final bool Function()? isOwnerCurrent;

  /// 本次启动标识，只用于诊断。
  final String launchId;

  /// 首版固定：红心、推荐池 0。
  static const PersonalFmMode mode = PersonalFmMode.normal;
  static const int songPoolId = 0;

  /// 待播候选上限。
  static const int maxCandidates = 10;
  static const int refillThreshold = 4;

  /// 回听历史上限。
  static const int maxHistory = 20;

  static const maxRefillAttempts = 3;
  static const recentLimit = 120;
  final _recent = <PersonalFmTrack>[];

  final List<PersonalFmTrack> _candidates = [];
  final List<PersonalFmTrack> _back = [];
  final List<PersonalFmTrack> _forward = [];
  final Set<String> _disliked = <String>{};
  final Set<String> _excluded = <String>{};

  PersonalFmTrack? _current;
  bool _active = false;
  bool _disposed = false;
  bool _finishPendingFeedback = false;
  String? _lastError;
  PersonalFmFeedbackState _feedbackState = PersonalFmFeedbackState.idle;
  Future<bool>? _refill;
  Future<void>? _feedback;
  int _refillEpoch = 0;
  int _blockedEpoch = -1;
  int _requestCount = 0;
  int _lifecycle = 0;

  bool get _canRequest => !_disposed && (isOwnerCurrent?.call() ?? true);

  /// 当前正在播放的推荐。
  PersonalFmTrack? get current => _current;

  /// 会话是否已启动。仅用户主动开播或重试后为真。
  bool get isActive => _active;

  /// 待播候选数量（已排除不喜欢与近期播过的歌）。
  int get pendingCount =>
      _candidates.where((track) => !_isExcluded(track)).length;

  /// 候选池里是否已有可播推荐。电台页据此决定是否需要补一轮请求。
  bool get hasCandidates => pendingCount > 0;

  /// 只把会话标记为「已准备」而不选曲：电台页先取候选、不自动开播。
  ///
  /// 返回 false 表示当前没有可播候选，会话保持未启动——调用方应请求一批
  /// 推荐后再试，而不是让 [peekNext] 在未启动的会话上永远返回 null。
  bool activateForBrowsing() {
    if (_disposed) return false;
    if (_active) return true;
    if (!hasCandidates) return false;
    _active = true;
    // 准备候选本身就是一次有效的状态变化，解除上一次补池退避。
    _blockedEpoch = -1;
    _notify();
    return true;
  }

  /// 可回听的条数。
  int get backCount => _back.length;

  /// 是否有可前进的历史（回听后再次点下一首）。
  bool get canGoForward => _forward.isNotEmpty;

  bool get isLoadingRecommendations => _refill != null || _feedback != null;

  Iterable<PersonalFmTrack> get candidates =>
      _candidates.where((track) => !_isExcluded(track));

  Iterable<PersonalFmTrack> get previousTracks sync* {
    yield* _back;
  }

  Iterable<PersonalFmTrack> get forwardTracks => _forward.reversed;

  /// 按实际播放顺序列出待播来源：先是回听暂存的前进栈，再是候选池。
  ///
  /// 回听项与候选项在界面上要分开表达（「回听」标记、数量边界），所以这里
  /// 一并给出区分它们的 [PersonalFmUpcomingEntry]，而不是只给歌曲。
  Iterable<PersonalFmUpcomingEntry> get upcomingEntries sync* {
    for (final track in forwardTracks) {
      yield PersonalFmUpcomingEntry(track: track, isFromHistory: true);
    }
    for (final track in candidates) {
      yield PersonalFmUpcomingEntry(track: track, isFromHistory: false);
    }
  }

  /// 候选池中实际可播的曲目（不含回听暂存项）。
  Iterable<PersonalFmTrack> get upcoming sync* {
    for (final entry in upcomingEntries) {
      yield entry.track;
    }
  }

  /// 最近一次请求的错误描述，供页面显示。
  String? get lastError => _lastError;

  /// 离曲反馈的同步状态。
  PersonalFmFeedbackState get feedbackState => _feedbackState;

  /// 本轮累计发出的 FM 请求数，仅用于诊断与功耗核对。
  int get requestCount => _requestCount;

  /// 是否处于「候选耗尽、需要用户重试」的状态。
  bool get isExhausted =>
      _active && peekNext() == null && !isLoadingRecommendations;

  bool _isExcluded(PersonalFmTrack track) {
    final keys = track.identityKeys;
    return keys.isEmpty ||
        keys.any(_disliked.contains) ||
        keys.any(_excluded.contains) ||
        track.song.hash.isEmpty;
  }

  void markShown(Iterable<PersonalFmTrack> tracks) {
    if (!_canRequest) return;
    _shown.retainAll(_candidates);
    _history.record(
      tracks.where(_candidates.contains).where(_shown.add),
      FmEvent.shown,
    );
  }

  Duration _played = Duration.zero;
  void addListeningTime(Duration delta) {
    final track = _current;
    if (track == null || !track.isRecommendation || !_canRequest) return;
    const threshold = Duration(seconds: 30);
    if (_played >= threshold) return;
    _played += delta;
    if (_played >= threshold) _history.record([track], FmEvent.listened);
  }

  /// 不消耗候选地下一次「下一首」会播什么。
  PersonalFmTrack? peekNext() {
    if (!_active) return null;
    return upcoming.firstOrNull;
  }

  /// 下一次「上一首」会回到哪一首；空表示历史用尽。
  PersonalFmTrack? peekPrevious() {
    if (!_active || _back.isEmpty) return null;
    return _back.last;
  }

  /// 取下一首；候选被过滤时最多额外补池两次，失败后进入退避直到状态变化。
  ///
  /// [allowRefill] 为 false 时只做纯查询，用于「不想为一次预解析付出请求」
  /// 的场景。
  Future<PersonalFmTrack?> ensureNextTrack({bool allowRefill = true}) async {
    if (!_active || !_canRequest) return null;
    final peeked = peekNext();
    if (peeked != null) return peeked;
    if (!allowRefill) return null;
    await ensureRecommendations();
    return peekNext();
  }

  /// 首次开播：请求首批推荐并选定第一首。
  Future<PersonalFmStartOutcome> start() async {
    if (!_canRequest) return PersonalFmStartOutcome.cancelled;
    if (_active) {
      // 电台页已经准备过候选：直接开始播放，不重复请求。
      return hasCandidates
          ? PersonalFmStartOutcome.started
          : PersonalFmStartOutcome.empty;
    }
    _lastError = null;
    // 候选已由页面准备过就不再请求；只有空池才拉一批。
    final ok = await ensureRecommendations();
    if (!_canRequest) return PersonalFmStartOutcome.cancelled;
    if (!ok) {
      final error = _lastError;
      return error == null
          ? PersonalFmStartOutcome.empty
          : PersonalFmStartOutcome.failed;
    }
    // 先激活再取首曲：peekNext 以 isActive 为前提，反过来会永远取到 null。
    _active = true;
    final first = peekNext();
    if (first == null) {
      _active = false;
      return PersonalFmStartOutcome.empty;
    }
    _notify();
    return PersonalFmStartOutcome.started;
  }

  /// 提交一次真正生效的切歌。只有提交过的候选才会离开候选池。
  void commit(PersonalFmTrack track, PersonalFmTrackSource source) {
    _active = true;
    final outgoing = _current;
    switch (source) {
      case PersonalFmTrackSource.candidate:
        if (outgoing != null &&
            !identical(outgoing, track) &&
            !outgoing.identityKeys.any(_disliked.contains)) {
          _back.add(outgoing);
        }
        _back.addAll(forwardTracks);
        _forward.clear();
        _candidates.remove(track);
        _history.record([track], FmEvent.skipped);
        _recent.add(track);
        if (_recent.length > recentLimit) _recent.removeAt(0);
      case PersonalFmTrackSource.history:
        final index = _back.indexOf(track);
        if (index < 0) return;
        if (outgoing != null &&
            !identical(outgoing, track) &&
            !outgoing.identityKeys.any(_disliked.contains)) {
          _forward.add(outgoing);
        }
        _forward.addAll(_back.skip(index + 1).toList().reversed);
        _back.removeRange(index, _back.length);
      case PersonalFmTrackSource.restored:
        final index = _forward.indexOf(track);
        if (index < 0) return;
        if (outgoing != null &&
            !identical(outgoing, track) &&
            !outgoing.identityKeys.any(_disliked.contains)) {
          _back.add(outgoing);
        }
        _back.addAll(_forward.skip(index + 1).toList().reversed);
        _forward.removeRange(index, _forward.length);
      case PersonalFmTrackSource.manual:
        if (outgoing != null &&
            !outgoing.identityKeys.any(_disliked.contains)) {
          _back.add(outgoing);
        }
        _candidates.removeWhere(track.matches);
        _forward.removeWhere(track.matches);
    }
    _played = Duration.zero;
    _current = track;
    // 回听时保留当前曲及其之后的已播曲，只裁剪较早的历史。
    final excess = _back.length + _forward.length - maxHistory;
    if (excess > 0) _back.removeRange(0, excess.clamp(0, _back.length));
    // 任何一次有效切歌都解除补池退避：下一位听众（或同一用户下一首）值得
    // 重新尝试，而不是被上一次失败永久卡住。
    _blockedEpoch = -1;
    _notify();
  }

  bool containsUpcoming(PersonalFmTrack track, PersonalFmTrackSource source) =>
      switch (source) {
        PersonalFmTrackSource.candidate =>
          _candidates.contains(track) && !_isExcluded(track),
        PersonalFmTrackSource.restored => _forward.contains(track),
        PersonalFmTrackSource.history => _back.contains(track),
        PersonalFmTrackSource.manual => false,
      };

  void removeUpcoming(
    PersonalFmTrack track,
    PersonalFmTrackSource source, {
    bool userInitiated = true,
  }) {
    if (!containsUpcoming(track, source)) return;
    if (source == PersonalFmTrackSource.candidate) {
      _candidates.remove(track);
      _excluded.addAll(track.identityKeys);
      if (userInitiated) _history.record([track], FmEvent.removed);
    } else if (source == PersonalFmTrackSource.restored) {
      _forward.remove(track);
    }
    _notify();
  }

  /// 把当前曲目标记为不喜欢，并从本条会话的候选与回听路径排除。
  ///
  /// 只做本机排除；是否已同步到酷狗由离曲反馈的 [feedbackState] 表示。
  void dislikeCurrent() {
    final current = _current;
    if (current == null) return;
    _disliked.addAll(current.identityKeys);
    _history.record([current], FmEvent.disliked);
    _candidates.removeWhere(current.matches);
    _back.removeWhere(current.matches);
    _forward.removeWhere(current.matches);
    _notify();
  }

  /// 上报一次离曲。
  ///
  /// [track] 是被离开的那一首（不是刚提交的新曲）。请求带副作用，因此
  /// 不重试、不改参数重发；失败只标记同步状态，不回滚已发生的播放。
  Future<void> reportDeparture(
    PersonalFmTrack track, {
    required PersonalFmAction action,
    required int playtimeSeconds,
    required bool isOverplay,
    bool finalDeparture = false,
  }) {
    if (!_canRequest || !_active) return Future<void>.value();
    if (isOverplay) _history.record([track], FmEvent.completed);
    final pending = _feedback ?? _refill;
    final lifecycle = _lifecycle;
    final remaining = pendingCount;
    bool belongsToSession() => _canRequest && _lifecycle == lifecycle;
    late final Future<void> request;
    request =
        Future<void>.sync(() async {
          if (pending != null) await pending;
          if (!belongsToSession() &&
              !_finishPendingFeedback &&
              !finalDeparture) {
            return;
          }
          if (!(isOwnerCurrent?.call() ?? true)) return;
          await _reportDeparture(
            track,
            action: action,
            playtimeSeconds: playtimeSeconds,
            isOverplay: isOverplay,
            remaining: remaining,
            acceptResponse: () => !finalDeparture && belongsToSession(),
          );
        }).whenComplete(() {
          if (identical(_feedback, request)) {
            _feedback = null;
            _notify();
          }
        });
    _feedback = request;
    return request;
  }

  Future<void> _reportDeparture(
    PersonalFmTrack track, {
    required PersonalFmAction action,
    required int playtimeSeconds,
    required bool isOverplay,
    required int remaining,
    required bool Function() acceptResponse,
  }) async {
    final playtime = playtimeSeconds < 0 ? 0 : playtimeSeconds;
    if (acceptResponse()) {
      _feedbackState = PersonalFmFeedbackState.syncing;
      _notify();
    }
    final watch = Stopwatch()..start();
    try {
      _requestCount++;
      final batch = await _api.personalFmFeedback(
        action: action,
        hash: track.song.hash,
        songId: track.songId,
        playtimeSeconds: playtime,
        remainSongCount: remaining,
        isOverplay: isOverplay,
        mode: mode,
        songPoolId: songPoolId,
      );
      if (!acceptResponse()) return;
      if (batch.ok) {
        _merge(batch.tracks);
        _feedbackState = PersonalFmFeedbackState.synced;
        _lastError = null;
      } else {
        _feedbackState = PersonalFmFeedbackState.failed;
        _lastError = '反馈未确认（status=${batch.status}）';
      }
    } on TimeoutException {
      // 请求已发出、结果未知：不重发，继续用当前缓冲。
      if (!acceptResponse()) return;
      _feedbackState = PersonalFmFeedbackState.unknown;
      _lastError = '反馈结果未知';
    } catch (error) {
      if (!acceptResponse()) return;
      _feedbackState = PersonalFmFeedbackState.unknown;
      _lastError = error.toString();
    } finally {
      debugPrint(
        '[KA Music][fm] feedback action=${action.apiValue} '
        'requests=$_requestCount elapsedMs=${watch.elapsedMilliseconds}',
      );
      if (acceptResponse()) _notify();
    }
  }

  /// 用户主动重试：清空退避与错误后重新补池。
  Future<bool> retry() async {
    if (!_active) return false;
    await retryRecommendations();
    return peekNext() != null;
  }

  /// 取一批推荐，**不选曲、不激活会话**。
  ///
  /// 电台页进入且候选为空时用它准备歌曲；是否补池仍由 [refillThreshold]
  /// 等低水位策略决定，页面不会为了打开而反复请求。上次失败且状态未变时
  /// 沿用退避直接返回 false，用户点重试才走 [retry]。
  Future<bool> ensureRecommendations({String reason = 'continuation'}) =>
      _ensureCandidates(minimum: 1, reason: reason);

  /// 播放事件在低水位时优先等待在途反馈，再决定是否单独补池。
  Future<void> replenishWhilePlaying(bool Function() canRefill) async {
    await _ensureCandidates(
      minimum: refillThreshold,
      reason: 'low_watermark',
      canRefill: canRefill,
    );
  }

  Future<bool> _ensureCandidates({
    required int minimum,
    required String reason,
    bool Function()? canRefill,
  }) async {
    final lifecycle = _lifecycle;
    bool needsRefill() =>
        _canRequest &&
        _lifecycle == lifecycle &&
        (canRefill?.call() ?? true) &&
        pendingCount < minimum;

    for (
      var feedback = _feedback;
      feedback != null && needsRefill();
      feedback = _feedback
    ) {
      await feedback;
    }
    if (needsRefill() && _blockedEpoch != _refillEpoch) {
      await _refillCandidates(reason, minimum);
    }
    return _canRequest && _lifecycle == lifecycle && hasCandidates;
  }

  /// 用户主动重试推荐：清退避后重新补池，**不要求会话已激活**。
  ///
  /// 与 [retry] 的区别只在于返回值判据：这里看的是候选池是否真的有歌，
  /// 而不是 [peekNext]——电台页准备候选时会话还没被激活。
  Future<bool> retryRecommendations() async {
    if (!_canRequest) return false;
    _blockedEpoch = -1;
    _lastError = null;
    return ensureRecommendations(reason: 'retry');
  }

  /// 结束会话并清空本次会话的全部缓冲。
  ///
  /// 账号 / API 切换与用户手动结束电台都会走到这里。
  void stop() {
    if (_disposed) return;
    _lifecycle++;
    _refill = null;
    _feedback = null;
    _active = false;
    _current = null;
    _candidates.clear();
    _back.clear();
    _forward.clear();
    _recent.clear();
    _shown.clear();
    _deferred.clear();
    _disliked.clear();
    _excluded.clear();
    _feedbackState = PersonalFmFeedbackState.idle;
    _lastError = null;
    _blockedEpoch = -1;
    _notify();
  }

  /// 单飞补池：并发调用共享同一次请求。
  Future<bool> _refillCandidates(String reason, int minimum) {
    final inFlight = _refill;
    if (inFlight != null) return inFlight;
    late final Future<bool> future;
    future = _runRefill(reason, minimum).whenComplete(() {
      if (identical(_refill, future)) {
        _refill = null;
        _notify();
      }
    });
    _refill = future;
    _notify();
    return future;
  }

  Future<bool> _runRefill(String reason, int minimum) async {
    if (!_canRequest) return false;
    _refillEpoch++;
    final epoch = _refillEpoch;
    final lifecycle = _lifecycle;
    bool belongsToSession() => _canRequest && _lifecycle == lifecycle;
    final watch = Stopwatch()..start();
    try {
      final ready = _history.ready;
      final before = pendingCount;
      _lastError = null;
      for (var attempt = 0; attempt < maxRefillAttempts; attempt++) {
        _requestCount++;
        try {
          final batch = await _api.personalFm(
            mode: mode,
            songPoolId: songPoolId,
            remainSongCount: pendingCount,
          );
          await ready;
          if (!belongsToSession()) return false;
          if (!batch.ok) {
            _lastError = '推荐暂不可用（status=${batch.status}）';
            break;
          }
          final filtered = _merge(batch.tracks);
          if (!filtered || pendingCount >= minimum) {
            break;
          }
        } catch (error) {
          if (!belongsToSession()) return false;
          _lastError = error is TimeoutException ? '推荐请求超时' : error.toString();
          break;
        }
      }
      if (!hasCandidates) _releaseDeferred();
      if (pendingCount == before) _blockedEpoch = epoch;
      if (hasCandidates) _lastError = null;
      _notify();
      return hasCandidates;
    } finally {
      debugPrint(
        '[KA Music][fm] refill reason=$reason '
        'requests=$_requestCount elapsedMs=${watch.elapsedMilliseconds}',
      );
    }
  }

  Set<String> _knownKeys() => {
    for (final track in [..._candidates, ?_current, ..._back, ..._forward])
      ...track.identityKeys,
    for (final track in _recent)
      if (_history.lookup(track) != null) ...track.identityKeys,
    ..._disliked,
    ..._excluded,
  };

  // 普通补池与离曲反馈共用过滤逻辑，反馈本身绝不重发。
  bool _merge(List<PersonalFmTrack> incoming) {
    final known = _knownKeys();
    var filtered = false;
    for (final track in incoming) {
      if (_candidates.length >= maxCandidates) break;
      final keys = track.identityKeys;
      if (_isExcluded(track) || keys.any(known.contains)) {
        filtered = true;
        continue;
      }
      known.addAll(keys);
      final record = _history.lookup(track);
      if (record == null) {
        _candidates.add(track);
      } else {
        filtered = true;
        if (!record.event.excluded && !_deferred.any(track.matches)) {
          _deferred.add(track);
          if (_deferred.length > maxCandidates * maxRefillAttempts) {
            _deferred.removeAt(0);
          }
        }
      }
    }
    return filtered;
  }

  // 只有完全没有新歌才降级。先恢复仅曝光的歌，最后只放行最早听过的一首。
  void _releaseDeferred() {
    final known = _knownKeys();
    PersonalFmTrack? oldest;
    int? oldestAt;
    for (final track in _deferred.toList()) {
      final keys = track.identityKeys;
      final record = _history.lookup(track);
      if (keys.any(known.contains) || record?.event.excluded == true) {
        _deferred.remove(track);
      } else if (record == null || record.event == FmEvent.shown) {
        _candidates.add(track);
        known.addAll(keys);
        _deferred.remove(track);
        if (_candidates.length >= maxCandidates) break;
      } else if (oldestAt == null || record.at < oldestAt) {
        oldest = track;
        oldestAt = record.at;
      }
    }
    if (!hasCandidates && oldest != null) {
      _candidates.add(oldest);
      _deferred.remove(oldest);
    }
  }

  void _notify() {
    if (_disposed) return;
    notifyListeners();
  }

  void allowPendingFeedbackToFinish() {
    _finishPendingFeedback = true;
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
