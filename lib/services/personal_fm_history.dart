import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/personal_fm_models.dart';

enum FmEvent {
  shown(1),
  skipped(3),
  listened(7),
  completed(14),
  removed(7),
  disliked(null);

  const FmEvent(this.days);
  final int? days;
  bool get excluded => this == removed || this == disliked;
}

typedef FmRecord = ({FmEvent event, int at});

/// 只保存标识和时间，不存歌名、播放地址或登录凭证。
class PersonalFmHistory {
  PersonalFmHistory(String ownerKey, {DateTime Function()? now})
    : _key =
          'personal_fm_history_v1.${base64Url.encode(utf8.encode(ownerKey))}',
      _now = now ?? DateTime.now;

  final String _key;
  final DateTime Function() _now;
  static final _events = FmEvent.values.asNameMap();
  final _records = <String, FmRecord>{};
  SharedPreferences? _prefs;
  late final Future<void> ready = _load();

  int get _time => _now().millisecondsSinceEpoch;

  int _expires(FmRecord record) =>
      record.at + Duration(days: record.event.days!).inMilliseconds;

  bool _expired(FmRecord record, int now) =>
      record.event.days != null && now >= _expires(record);

  bool _stronger(FmRecord a, FmRecord b) {
    if (a.event.excluded || b.event.excluded) {
      return a.event.index > b.event.index;
    }
    if (a.event == FmEvent.shown || b.event == FmEvent.shown) {
      return a.event.index > b.event.index;
    }
    return _expires(a) > _expires(b);
  }

  Future<void> _load() async {
    try {
      final prefs = _prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key);
      if (raw == null) return;
      final json = jsonDecode(raw) as Map<String, dynamic>;
      final now = _time;
      for (final entry in json.entries) {
        if (entry.value case [String name, int at]) {
          final event = _events[name];
          if (event == null) continue;
          final record = (event: event, at: at);
          if (!_expired(record, now)) _records[entry.key] = record;
        }
      }
      if (_records.length != json.length) await _save();
    } catch (error) {
      debugPrint('[fm] history unavailable: ${error.runtimeType}');
    }
  }

  FmRecord? lookup(PersonalFmTrack track) {
    FmRecord? best;
    final now = _time;
    for (final key in track.identityKeys) {
      final record = _records[key];
      if (record == null || _expired(record, now)) continue;
      if (best == null ||
          _stronger(record, best) ||
          (record.event == best.event && record.at > best.at)) {
        best = record;
      }
    }
    return best;
  }

  void record(Iterable<PersonalFmTrack> tracks, FmEvent event) {
    final now = _time;
    var changed = false;
    for (final track in tracks) {
      if (!track.isRecommendation) continue;
      final previous = lookup(track);
      // 降级补入的旧歌仅展示、或回听时快切，都不能缩短原冷却时间。
      final next = (event: event, at: now);
      if (previous != null && _stronger(previous, next)) continue;
      for (final key in track.identityKeys) {
        _records[key] = next;
        changed = true;
      }
    }
    if (changed) {
      _records.removeWhere((_, record) => _expired(record, now));
      unawaited(_save());
    }
  }

  Future<void> _save() async {
    try {
      await _prefs?.setString(
        _key,
        jsonEncode({
          for (final e in _records.entries)
            e.key: [e.value.event.name, e.value.at],
        }),
      );
    } catch (error) {
      debugPrint('[fm] history write failed: ${error.runtimeType}');
    }
  }
}
