import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../core/api_client.dart';
import '../models/music_models.dart';
import 'music_api.dart';

typedef PlaylistOrderTarget = ({
  String userId,
  String listId,
  String apiBase,
  int sourceRevision,
  int accountRevision,
});

enum PlaylistOrderProblem { invalid, conflict, inactive, unavailable, pending }

class PlaylistOrderException implements Exception {
  const PlaylistOrderException(
    this.message, [
    this.problem = PlaylistOrderProblem.invalid,
  ]);

  final String message;
  final PlaylistOrderProblem problem;

  @override
  String toString() => message;
}

class PlaylistOrderEntry {
  const PlaylistOrderEntry(this.fileId, this.position, this.song);

  final String fileId;
  final int position;
  final Song song;

  bool get editable => song.hash.trim().isNotEmpty && song.title != '未知歌曲';
}

class PlaylistOrderSnapshot {
  PlaylistOrderSnapshot._(
    this.target,
    this.version,
    List<PlaylistOrderEntry> entries,
  ) : entries = List.unmodifiable(entries);

  final PlaylistOrderTarget target;
  final int version;
  final List<PlaylistOrderEntry> entries;

  List<Song> get songs => [
    for (final entry in entries)
      if (entry.song.hash.trim().isNotEmpty) entry.song,
  ];

  List<String> mergeDraft(List<String> fileIds) {
    final editableIds = entries
        .where((entry) => entry.editable)
        .map((entry) => entry.fileId)
        .toSet();
    if (fileIds.length != editableIds.length ||
        fileIds.toSet().length != editableIds.length ||
        !editableIds.containsAll(fileIds)) {
      throw const PlaylistOrderException('排序草稿不完整，请重新加载');
    }
    var index = 0;
    return [
      for (final entry in entries)
        entry.editable ? fileIds[index++] : entry.fileId,
    ];
  }
}

class PlaylistOrderPending extends PlaylistOrderException {
  const PlaylistOrderPending({required this.accepted})
    : super(
        accepted ? '酷狗已受理，暂未确认最新顺序' : '暂时无法确认排序是否已保存',
        PlaylistOrderProblem.pending,
      );

  final bool accepted;
}

class PlaylistOrdering {
  PlaylistOrdering(this._api);

  final MusicApi _api;
  static const pageSize = 300;

  Future<PlaylistOrderSnapshot> load(
    PlaylistOrderTarget target, {
    required bool Function() isCurrent,
  }) async {
    final entries = <PlaylistOrderEntry>[];
    final seenIds = <String>{};
    final seenPositions = <int>{};
    int? version;
    int? total;
    for (var page = 1; page <= 500; page++) {
      final result = await _read(target, page, pageSize, isCurrent);
      if (version == null && result.version == null) {
        throw const PlaylistOrderException('云端未返回歌单版本');
      }
      if ((version != null &&
              result.version != null &&
              version != result.version) ||
          (total != null && result.total != null && total != result.total)) {
        throw const PlaylistOrderException(
          '歌单在加载期间发生变化，请重新加载',
          PlaylistOrderProblem.conflict,
        );
      }
      version ??= result.version;
      total ??= result.total;
      for (final item in result.rows) {
        final row = asMap(item);
        final id = asString(row['fileid'])?.trim();
        final sort = _nonNegativeInt(row['sort']);
        if (id == null ||
            !_positiveId.hasMatch(id) ||
            sort == null ||
            !seenIds.add(id) ||
            !seenPositions.add(sort)) {
          throw const PlaylistOrderException('歌单包含缺失或重复的排序数据，请重新加载');
        }
        final song = Song.fromPlaylist({
          ...row,
          'fileid': id,
          'name': _title(row),
        });
        entries.add(PlaylistOrderEntry(id, sort, song));
      }
      if (result.rows.length > pageSize ||
          (total != null && entries.length > total)) {
        throw const PlaylistOrderException('云端歌单数量不一致，请重新加载');
      }
      if (entries.length == total || result.rows.length < pageSize) {
        if (total != null && entries.length != total) {
          throw const PlaylistOrderException('云端歌单尚未完整加载，请重新加载');
        }
        entries.sort((a, b) => a.position.compareTo(b.position));
        return PlaylistOrderSnapshot._(target, version!, entries);
      }
    }
    throw const PlaylistOrderException('歌单过大，暂时无法调整顺序');
  }

  Future<PlaylistOrderSnapshot> save(
    PlaylistOrderSnapshot snapshot,
    List<String> draft, {
    required bool Function() isCurrent,
    required Future<void> Function() invalidate,
  }) async {
    final expected = snapshot.mergeDraft(draft);
    if (_matches(snapshot, expected)) return snapshot;
    final latest = await _read(snapshot.target, 1, 1, isCurrent);
    if (latest.version != snapshot.version ||
        (latest.total != null && latest.total != snapshot.entries.length)) {
      throw _conflict;
    }
    final payload = [
      for (var i = 0; i < expected.length; i++) '${expected[i]}|$i',
    ].join(',');
    int? writeStatus;
    try {
      final response = asMap(
        await _api.saveCloudPlaylistOrder(
          snapshot.target.listId,
          snapshot.version,
          payload,
          isCurrent: isCurrent,
        ),
      );
      writeStatus = _nonNegativeInt(response['status']);
    } on ApiException catch (error) {
      final status = error.statusCode;
      if (status == 409 || status == 412) throw _conflict;
      if (status != null && status >= 400 && status < 500 && status != 408) {
        throw PlaylistOrderException(
          status == 404 ? '当前音乐接口未提供歌曲排序服务' : '音乐接口拒绝了本次排序（HTTP $status）',
          status == 404
              ? PlaylistOrderProblem.unavailable
              : PlaylistOrderProblem.invalid,
        );
      }
      if (status == null) throw PlaylistOrderException(error.message);
    } on TimeoutException {
      // The server may have processed the write before the connection failed.
    } on http.ClientException {
      // Confirm the result by reading the cloud order.
    }
    if (writeStatus != null && writeStatus != 1) {
      // An external edit can still occur between preflight and submission.
      final afterRejection = await _read(snapshot.target, 1, 1, isCurrent);
      if (afterRejection.version != snapshot.version ||
          (afterRejection.total != null &&
              afterRejection.total != snapshot.entries.length)) {
        throw _conflict;
      }
      throw const PlaylistOrderException('酷狗拒绝了本次排序，请稍后重试');
    }
    await invalidate();
    _ensureCurrent(isCurrent);
    return confirm(
      snapshot,
      draft,
      accepted: writeStatus == 1,
      isCurrent: isCurrent,
    );
  }

  Future<PlaylistOrderSnapshot> confirm(
    PlaylistOrderSnapshot original,
    List<String> draft, {
    required bool accepted,
    required bool Function() isCurrent,
  }) async {
    final expected = original.mergeDraft(draft);
    late final PlaylistOrderSnapshot current;
    try {
      current = await load(original.target, isCurrent: isCurrent);
    } on Exception {
      _ensureCurrent(isCurrent);
      throw PlaylistOrderPending(accepted: accepted);
    }
    if (_matches(current, expected)) return current;
    if (current.version == original.version &&
        _matches(current, original.entries.map((e) => e.fileId).toList())) {
      if (accepted) throw const PlaylistOrderPending(accepted: true);
      throw const PlaylistOrderException('云端顺序仍未改变，可以重新保存');
    }
    throw _conflict;
  }

  Future<({List<dynamic> rows, int? version, int? total})> _read(
    PlaylistOrderTarget target,
    int page,
    int size,
    bool Function() isCurrent,
  ) async {
    _ensureCurrent(isCurrent);
    final response = asMap(
      await _api.cloudPlaylistOrderPage(
        target.listId,
        page: page,
        pageSize: size,
        isCurrent: isCurrent,
      ),
    );
    _ensureCurrent(isCurrent);
    final status = response['status'];
    if (status != null
        ? _nonNegativeInt(status) != 1
        : _nonNegativeInt(response['error_code']) != 0) {
      throw const PlaylistOrderException('无法读取酷狗歌单，请检查登录状态后重试');
    }
    final data = asMap(response['data'] ?? response);
    final rows = [
      data['info'],
      data['songs'],
      data['list'],
      response['info'],
    ].whereType<List>().firstOrNull;
    if (rows == null) {
      throw const PlaylistOrderException('云端未返回完整歌曲条目');
    }
    final info = asMap(data['list_info']);
    final rawVersion =
        info['list_ver'] ?? data['list_ver'] ?? response['list_ver'];
    final rawTotal =
        data['count'] ??
        data['total'] ??
        response['count'] ??
        response['total'] ??
        info['count'] ??
        info['total'];
    final version = _nonNegativeInt(rawVersion);
    final total = _nonNegativeInt(rawTotal);
    if ((rawVersion != null && version == null) ||
        (rawTotal != null && total == null)) {
      throw const PlaylistOrderException('云端返回了无效的歌单版本或数量');
    }
    return (rows: rows, version: version, total: total);
  }

  static final _positiveId = RegExp(r'^[1-9][0-9]*$');
  static final _audioExtension = RegExp(
    r'\.(mp3|flac|wav|aac|m4a|ogg|wma|ape)$',
    caseSensitive: false,
  );
  static final _placeholder = RegExp(r'^(?:.* - )?(未知歌曲|未命名)$');
  static const _conflict = PlaylistOrderException(
    '歌单已在其他设备或页面更新，请重新加载',
    PlaylistOrderProblem.conflict,
  );

  static String _title(Map<String, dynamic> row) {
    final name =
        [row['name'], row['filename'], row['audio_name'], row['songname']]
            .whereType<String>()
            .map((value) => value.trim())
            .firstWhere((value) => value.isNotEmpty, orElse: () => '未知歌曲');
    final title = name.replaceFirst(_audioExtension, '').trim();
    return title.isEmpty || _placeholder.hasMatch(title) ? '未知歌曲' : title;
  }

  static bool _matches(PlaylistOrderSnapshot snapshot, List<String> ids) =>
      listEquals(snapshot.entries.map((entry) => entry.fileId).toList(), ids);

  static int? _nonNegativeInt(Object? value) {
    final parsed = int.tryParse(value?.toString() ?? '');
    return parsed != null && parsed >= 0 ? parsed : null;
  }

  static void _ensureCurrent(bool Function() isCurrent) {
    if (!isCurrent()) {
      throw const PlaylistOrderException(
        '账号、音乐接口或歌单已变化，请重新打开排序',
        PlaylistOrderProblem.inactive,
      );
    }
  }
}
