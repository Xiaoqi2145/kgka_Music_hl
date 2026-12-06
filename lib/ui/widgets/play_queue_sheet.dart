import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/personal_fm_session.dart';
import 'artwork.dart';
import 'listenable_selector.dart';

const double _queueRowExtent = 68;
const double _queueTileHeight = 64;
const double _queueHeadingExtent = 36;

/// 行类型：电台分组标题，或一首歌。
enum _QueueRowKind { heading, song }

typedef _QueueRow = ({
  _QueueRowKind kind,
  String? label,
  Song? song,
  PersonalFmSelection? fm,
});

int _currentQueueIndex(PlayerController player) {
  final currentHash = player.currentSong?.hash;
  if (currentHash == null || currentHash.isEmpty) return 0;
  final index = player.queue.indexWhere((song) => song.hash == currentHash);
  return index < 0 ? 0 : index;
}

String _songIdentityOf(Song song) => song.hash.isNotEmpty ? song.hash : song.id;

/// 构造行表的纯函数，只在队列结构真的变化时调用。
///
/// 旧实现在 AnimatedBuilder 里每次通知都重建整张行表。PlayerController 的
/// 通知点极密（补池、缓冲、歌词、下载进度等数十处），一次无关通知就会
/// 连同可见行的整棵子树一起重跑。现在行表按结构指纹缓存复用。
List<_QueueRow> _buildRows(PlayerController player, bool isFm) {
  final rows = <_QueueRow>[];
  if (!isFm) {
    for (final song in player.queue) {
      rows.add((kind: _QueueRowKind.song, label: null, song: song, fm: null));
    }
    return rows;
  }
  final entries = player.personalFmQueueEntries;
  if (entries.isNotEmpty) {
    rows.add((
      kind: _QueueRowKind.heading,
      label: '播放队列',
      song: null,
      fm: null,
    ));
    for (final entry in entries) {
      rows.add((kind: _QueueRowKind.song, label: null, song: null, fm: entry));
    }
  }
  final candidates = player.personalFmCandidates;
  if (candidates.isNotEmpty) {
    rows.add((
      kind: _QueueRowKind.heading,
      label: '为你推荐',
      song: null,
      fm: null,
    ));
    for (final entry in candidates) {
      rows.add((kind: _QueueRowKind.song, label: null, song: null, fm: entry));
    }
  }
  return rows;
}

/// 行身份的稳定 key。
///
/// 旧实现是 ValueKey('queue-曲hash-下标')：下标参与身份，删掉一行后其后所有
/// 行的 key 全部变化，元素整片重建，Artwork 重新走一遍异步磁盘读取，表现为
/// 封面闪烁。这里改用歌曲身份，下标只作为重复入队时的去重序号。
String _rowIdentity(_QueueRow row) {
  if (row.kind == _QueueRowKind.heading) {
    return 'heading:${row.label ?? ''}';
  }
  final fm = row.fm;
  if (fm != null) {
    final launch = fm.session.launchId;
    final dedupe = fm.track.dedupeKey;
    final source = fm.source?.name ?? 'current';
    return 'fm:$launch:$dedupe:$source';
  }
  final song = row.song;
  return song == null ? 'empty' : 'song:${_songIdentityOf(song)}';
}

List<_QueueRow> _rowsWithKeys(
  PlayerController player,
  bool isFm,
  List<String> keysOut,
) {
  final rows = _buildRows(player, isFm);
  final seen = <String, int>{};
  for (final row in rows) {
    final identity = _rowIdentity(row);
    final count = seen[identity] ?? 0;
    seen[identity] = count + 1;
    keysOut.add(count == 0 ? identity : '$identity#$count');
  }
  return rows;
}

/// 打开同一套队列界面（播放页与迷你播放器共用）。
void showPlayQueueSheet(
  BuildContext context,
  PlayerController player, {
  bool fromRadio = false,
}) {
  void removeFromQueue(
    BuildContext sheetContext,
    int index, {
    VoidCallback? dismiss,
  }) {
    if (player.personalFmQueueEntries.isNotEmpty) return;
    void closeSheet() {
      if (dismiss != null) {
        dismiss();
      } else {
        Navigator.of(sheetContext).pop();
      }
    }

    final newQueue = List<Song>.of(player.queue);
    if (index < 0 || index >= newQueue.length) return;
    final removed = newQueue.removeAt(index);
    final current = player.currentSong;
    if (current == null) return;

    if (removed.hash == current.hash) {
      final nextIndex = index.clamp(0, newQueue.length - 1);
      if (newQueue.isEmpty) {
        closeSheet();
        player.updateQueueContext([current]);
        return;
      }
      closeSheet();
      player.playSong(newQueue[nextIndex], queue: newQueue);
    } else {
      player.updateQueueContext(newQueue);
    }
  }

  Widget queueHeader(BuildContext context, {VoidCallback? onClose}) {
    return AnimatedBuilder(
      animation: player,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final count = player.queue.length;
        final title = fromRadio || player.personalFmQueueEntries.isNotEmpty
            ? '红心电台'
            : '播放列表  $count';
        return Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: .65),
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
              ),
              if (onClose != null)
                IconButton(
                  tooltip: '关闭',
                  onPressed: onClose,
                  icon: const Icon(Icons.close_rounded),
                  color: scheme.onSurfaceVariant,
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
        );
      },
    );
  }

  Widget queueList(BuildContext sheetContext, {VoidCallback? dismiss}) {
    return _PlayQueueListView(
      player: player,
      sheetContext: sheetContext,
      dismiss: dismiss,
      fromRadio: fromRadio,
      onRemove: (index) =>
          removeFromQueue(sheetContext, index, dismiss: dismiss),
    );
  }

  final size = MediaQuery.sizeOf(context);
  final scheme = Theme.of(context).colorScheme;
  final isLandscape = size.width > size.height;
  if (!isLandscape) {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: scheme.surfaceContainerLow,
      elevation: 0,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            queueHeader(sheetContext),
            Flexible(child: queueList(sheetContext)),
          ],
        ),
      ),
    );
    return;
  }

  final drawerWidth = (size.width * .38).clamp(320.0, 560.0);
  // 宽屏下走和歌单侧边面板同一条动效：右侧滑入 + 遮罩淡入，260ms。
  //
  // 旧实现是 OverlayEntry 直接 insert：面板和遮罩在**同一帧**里以最终位置一
  // 次性出现，首帧既要完成整屏列表构建 + 首屏封面解码，又要配合打开的点击手
  // 势做一次全屏合成，中间没有任何能被渲染管线吸收的过渡帧，整段开销都压成
  // 一次长任务。现在位移交给 SlideTransition（只改图层变换，不触发重排），
  // 遮罩用 FadeTransition，列表内容与交互完全不变。
  showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭播放列表',
    barrierColor: Colors.black54,
    transitionDuration: const Duration(milliseconds: 260),
    pageBuilder: (dialogContext, _, _) => Align(
      alignment: Alignment.centerRight,
      child: Material(
        color: Theme.of(dialogContext).colorScheme.surfaceContainerLow,
        borderRadius: const BorderRadius.horizontal(left: Radius.circular(20)),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: drawerWidth,
          height: double.infinity,
          child: SafeArea(
            child: Column(
              children: [
                queueHeader(
                  dialogContext,
                  onClose: () => Navigator.of(dialogContext).pop(),
                ),
                Expanded(
                  child: queueList(
                    dialogContext,
                    dismiss: () => Navigator.of(dialogContext).pop(),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
    transitionBuilder: (context, animation, secondaryAnimation, child) {
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
      );
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curved),
        child: child,
      );
    },
  );
}

class _PlayQueueListView extends StatefulWidget {
  const _PlayQueueListView({
    required this.player,
    required this.sheetContext,
    required this.onRemove,
    required this.fromRadio,
    this.dismiss,
  });

  final PlayerController player;
  final BuildContext sheetContext;
  final VoidCallback? dismiss;
  final ValueChanged<int> onRemove;
  final bool fromRadio;

  @override
  State<_PlayQueueListView> createState() => _PlayQueueListViewState();
}

class _PlayQueueListViewState extends State<_PlayQueueListView> {
  final _controller = ScrollController();
  var _positioned = false;
  var _positionAttempts = 0;

  List<_QueueRow>? _rows;
  List<String> _keys = const <String>[];
  Object? _rowsSignature;

  @override
  void initState() {
    super.initState();
    widget.player.addListener(_onPlayerChanged);
    WidgetsBinding.instance.addPostFrameCallback(_positionCurrentSong);
  }

  @override
  void didUpdateWidget(covariant _PlayQueueListView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.player, widget.player)) {
      oldWidget.player.removeListener(_onPlayerChanged);
      widget.player.addListener(_onPlayerChanged);
      _rows = null;
      _keys = const <String>[];
      _rowsSignature = null;
      _positioned = false;
      _positionAttempts = 0;
      WidgetsBinding.instance.addPostFrameCallback(_positionCurrentSong);
    }
  }

  @override
  void dispose() {
    widget.player.removeListener(_onPlayerChanged);
    _controller.dispose();
    super.dispose();
  }

  /// 结构指纹：只覆盖决定行集合与行身份的字段。
  Object _signature() {
    final player = widget.player;
    final entries = player.personalFmQueueEntries;
    return Object.hash(
      widget.fromRadio,
      identityHashCode(player.queue),
      player.queue.length,
      identityHashCode(entries),
      entries.length,
    );
  }

  /// 只有行集合变化才重建列表。
  ///
  /// 选中态、播放/暂停等高频状态由每行的 ListenableSelector 各自订阅，
  /// 未受影响的行不参与重建。
  ///
  /// 电台模式不参与缓存：候选池是惰性 generate 出来的 Iterable，每次访问都是
  /// 新对象，拿不到可靠的结构指纹；而且电台列表本身很短，逐次重建代价可接受。
  void _onPlayerChanged() {
    if (!mounted) return;
    if (_usesFmLayout) {
      setState(() {});
      return;
    }
    if (_rows == null) return;
    if (_signature() == _rowsSignature) return;
    setState(() {});
  }

  bool get _usesFmLayout =>
      widget.fromRadio || widget.player.personalFmQueueEntries.isNotEmpty;

  List<_QueueRow> _resolveRows(bool isFm) {
    if (isFm) {
      // 电台列表不缓存，见 [_onPlayerChanged]。
      final keys = <String>[];
      final rows = _rowsWithKeys(widget.player, true, keys);
      _rows = rows;
      _keys = keys;
      return rows;
    }
    final signature = _signature();
    final cached = _rows;
    if (cached != null && signature == _rowsSignature) return cached;
    final keys = <String>[];
    final rows = _rowsWithKeys(widget.player, false, keys);
    _rows = rows;
    _keys = keys;
    _rowsSignature = signature;
    return rows;
  }

  /// 当前曲目行的顶部偏移；行表不可用时返回 null。
  double? _currentRowTop() {
    final rows = _rows;
    if (rows == null || rows.isEmpty) return null;
    final currentHash = widget.player.currentSong?.hash;
    var top = 0.0;
    for (final row in rows) {
      if (row.kind == _QueueRowKind.heading) {
        top += _queueHeadingExtent;
        continue;
      }
      final fm = row.fm;
      final isCurrent = fm != null
          ? fm.source == null
          : (currentHash != null &&
                currentHash.isNotEmpty &&
                currentHash == row.song?.hash);
      if (isCurrent) return top;
      top += _queueRowExtent;
    }
    return null;
  }

  void _positionCurrentSong([Duration? _]) {
    if (!mounted || _positioned) return;
    if (!_controller.hasClients) {
      if (_positionAttempts++ < 3) {
        WidgetsBinding.instance.addPostFrameCallback(_positionCurrentSong);
      }
      return;
    }
    _positioned = true;

    final maxOffset = _controller.position.maxScrollExtent;
    if (maxOffset <= 0) return;
    final viewport = _controller.position.viewportDimension;
    final measured = _currentRowTop();
    final fallback = widget.fromRadio
        ? 0.0
        : _currentQueueIndex(widget.player) * _queueRowExtent;
    final currentRowOffset = measured ?? fallback;
    final offset = (6 + currentRowOffset - (viewport - _queueRowExtent) / 2)
        .clamp(0.0, maxOffset)
        .toDouble();
    if (offset != _controller.offset) _controller.jumpTo(offset);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final player = widget.player;
    final isFm = widget.fromRadio || player.personalFmQueueEntries.isNotEmpty;
    final rows = _resolveRows(isFm);

    if (rows.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 36),
        child: Center(
          child: Text(
            isFm ? '暂无电台曲目' : '播放队列为空',
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _controller,
      itemExtent: isFm ? null : _queueRowExtent,
      itemExtentBuilder: isFm
          ? (index, _) => index < rows.length
                ? rows[index].kind == _QueueRowKind.heading
                      ? _queueHeadingExtent
                      : _queueRowExtent
                : null
          : null,
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
      itemCount: rows.length,
      itemBuilder: (context, index) {
        final row = rows[index];
        final key = _keys.length > index ? _keys[index] : index.toString();
        if (row.kind == _QueueRowKind.heading) {
          return Padding(
            key: ValueKey(key),
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                row.label ?? '',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
          );
        }
        return _PlayQueueRow(
          key: ValueKey(key),
          player: player,
          row: row,
          ordinal: index,
          isFm: isFm,
          sheetContext: widget.sheetContext,
          dismiss: widget.dismiss,
          onRemove: widget.onRemove,
        );
      },
    );
  }
}

/// 队列里的一行歌曲。
///
/// 行内容是常量，只有「是否为当前曲目」「是否在播放」会变。这两项各由一层
/// ListenableSelector 订阅，其它通知不会让未受影响的行走构建。
class _PlayQueueRow extends StatelessWidget {
  const _PlayQueueRow({
    super.key,
    required this.player,
    required this.row,
    required this.ordinal,
    required this.isFm,
    required this.sheetContext,
    required this.onRemove,
    this.dismiss,
  });

  final PlayerController player;
  final _QueueRow row;

  /// 列表下标，用于显示序号与定位删除。
  final int ordinal;
  final bool isFm;
  final BuildContext sheetContext;
  final VoidCallback? dismiss;
  final ValueChanged<int> onRemove;

  @override
  Widget build(BuildContext context) {
    final fm = row.fm;
    final song = fm?.track.song ?? row.song;
    if (song == null) return const SizedBox.shrink();

    final identity = _songIdentityOf(song);
    final dismissible = fm == null
        ? player.queue.length > 1
        : fm.source != null && fm.source != PersonalFmTrackSource.history;

    Widget buildTile(bool isActive, bool playing) {
      final scheme = Theme.of(context).colorScheme;
      final sourceLabel = fm?.source == PersonalFmTrackSource.manual
          ? '插播'
          : fm?.source == PersonalFmTrackSource.history
          ? '已播'
          : fm?.source == PersonalFmTrackSource.restored
          ? (fm!.track.isRecommendation ? '回听' : '回听插播')
          : null;
      final subtitle = sourceLabel == null
          ? song.artist
          : '${song.artist} · $sourceLabel';
      final indexLabel = (ordinal + 1).toString();
      return Container(
        height: _queueTileHeight,
        margin: const EdgeInsets.symmetric(vertical: 2),
        decoration: BoxDecoration(
          color: isActive ? scheme.primary.withValues(alpha: .08) : null,
          borderRadius: BorderRadius.circular(14),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: ListTile(
            dense: true,
            minVerticalPadding: 0,
            selected: isActive,
            selectedColor: scheme.primary,
            tileColor: Colors.transparent,
            selectedTileColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 2,
            ),
            leading: SizedBox(
              width: isFm ? 50 : 76,
              child: Row(
                children: [
                  if (!isFm) ...[
                    SizedBox(
                      width: 20,
                      child: Text(
                        indexLabel,
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: isActive
                              ? scheme.primary
                              : scheme.onSurfaceVariant,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Artwork(url: song.coverUrl, size: 50, borderRadius: 10),
                ],
              ),
            ),
            title: Text(
              song.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleSmall?.copyWith(
                color: isActive ? scheme.primary : scheme.onSurface,
                fontWeight: FontWeight.w700,
              ),
            ),
            subtitle: Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: isActive
                    ? scheme.primary.withValues(alpha: .78)
                    : scheme.onSurfaceVariant,
              ),
            ),
            trailing: isActive
                ? Icon(
                    playing ? Icons.equalizer_rounded : Icons.pause_rounded,
                    size: 18,
                    color: scheme.primary,
                  )
                : null,
            onTap: () {
              final dismissCallback = dismiss;
              if (dismissCallback != null) {
                dismissCallback();
              } else {
                Navigator.of(sheetContext).pop();
              }
              if (fm != null) {
                player.playPersonalFmSong(fm);
              } else {
                player.playSong(song, queue: player.queue);
              }
            },
          ),
        ),
      );
    }

    final tile = ListenableSelector<PlayerController, bool>(
      listenable: player,
      selector: (_, p) {
        if (fm != null) return fm.source == null;
        if (identity.isEmpty) return false;
        final current = p.currentSong;
        if (current == null) return false;
        return _songIdentityOf(current) == identity;
      },
      builder: (context, isActive) {
        return ListenableSelector<PlayerController, bool>(
          listenable: player,
          selector: (_, p) => isActive && p.isPlaying,
          builder: (context, playing) => buildTile(isActive, playing),
        );
      },
    );

    if (!dismissible) return tile;
    // 电台行沿用 ValueKey(fm)：record 的 == 是结构比较，身份稳定，且已有调用方
    // 按这个 key 定位。普通队列行走外层行 key，这里不再重复带下标。
    return Dismissible(
      key: fm != null ? ValueKey(fm) : ValueKey('dismiss:$identity'),
      direction: DismissDirection.endToStart,
      confirmDismiss: fm == null
          ? null
          : (_) async {
              player.removePersonalFmSong(fm);
              return false;
            },
      background: Container(
        height: _queueTileHeight,
        alignment: Alignment.centerRight,
        margin: const EdgeInsets.symmetric(vertical: 2),
        padding: const EdgeInsets.only(right: 16),
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.errorContainer,
          borderRadius: BorderRadius.circular(14),
        ),
        child: Icon(
          Icons.delete_outline_rounded,
          color: Theme.of(context).colorScheme.onErrorContainer,
        ),
      ),
      onDismissed: fm == null ? (_) => onRemove(ordinal) : null,
      child: tile,
    );
  }
}
