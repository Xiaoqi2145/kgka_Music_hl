import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import '../../services/personal_fm_session.dart';
import 'artwork.dart';

const double _queueRowExtent = 68;
const double _queueTileHeight = 64;
const double _queueHeadingExtent = 36;

int _currentQueueIndex(PlayerController player) {
  final currentHash = player.currentSong?.hash;
  if (currentHash == null || currentHash.isEmpty) return 0;
  final index = player.queue.indexWhere((song) => song.hash == currentHash);
  return index < 0 ? 0 : index;
}

/// Opens the same queue surface from the player and the mini player.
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
                  fromRadio || player.personalFmQueueEntries.isNotEmpty
                      ? '红心电台'
                      : '播放列表  ${player.queue.length}',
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
  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (overlayContext) => Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            onTap: entry.remove,
            child: const ColoredBox(color: Colors.black54),
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: Material(
            color: Theme.of(overlayContext).colorScheme.surfaceContainerLow,
            borderRadius: const BorderRadius.horizontal(
              left: Radius.circular(20),
            ),
            clipBehavior: Clip.antiAlias,
            child: SizedBox(
              width: drawerWidth,
              height: double.infinity,
              child: SafeArea(
                child: Column(
                  children: [
                    queueHeader(overlayContext, onClose: entry.remove),
                    Expanded(
                      child: queueList(overlayContext, dismiss: entry.remove),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
  Overlay.of(context).insert(entry);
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

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(_positionCurrentSong);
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
    final fmEntries = widget.player.personalFmQueueEntries;
    final currentRowOffset = fmEntries.isNotEmpty
        ? _queueHeadingExtent +
              fmEntries.indexWhere((entry) => entry.source == null) *
                  _queueRowExtent
        : widget.fromRadio
        ? 0.0
        : _currentQueueIndex(widget.player) * _queueRowExtent;
    final offset = (6 + currentRowOffset - (viewport - _queueRowExtent) / 2)
        .clamp(0.0, maxOffset)
        .toDouble();
    if (offset != _controller.offset) _controller.jumpTo(offset);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.player,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final player = widget.player;
        final fmEntries = player.personalFmQueueEntries;
        final isFm = widget.fromRadio || fmEntries.isNotEmpty;
        final candidates = isFm
            ? player.personalFmCandidates.toList()
            : const <PersonalFmSelection>[];
        final rows = <({String? label, PersonalFmSelection? entry})>[
          if (fmEntries.isNotEmpty) ...[
            (label: '播放队列', entry: null),
            for (final entry in fmEntries) (label: null, entry: entry),
          ],
          if (candidates.isNotEmpty) ...[
            (label: '为你推荐', entry: null),
            for (final entry in candidates) (label: null, entry: entry),
          ],
        ];
        final songs = player.queue;
        if (isFm ? rows.isEmpty : songs.isEmpty) {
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
                    ? rows[index].label == null
                          ? _queueRowExtent
                          : _queueHeadingExtent
                    : null
              : null,
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 12),
          itemCount: isFm ? rows.length : songs.length,
          itemBuilder: (context, index) {
            final row = isFm ? rows[index] : null;
            if (row?.label case final label?) {
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    label,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
              );
            }
            final fm = row?.entry;
            final song = fm?.track.song ?? songs[index];
            final active = fm == null
                ? player.currentSong?.hash == song.hash
                : fm.source == null;
            final dismissible = fm == null
                ? songs.length > 1
                : !active && fm.source != PersonalFmTrackSource.history;
            final sourceLabel = fm?.source == PersonalFmTrackSource.manual
                ? '插播'
                : fm?.source == PersonalFmTrackSource.history
                ? '已播'
                : fm?.source == PersonalFmTrackSource.restored
                ? (fm!.track.isRecommendation ? '回听' : '回听插播')
                : null;
            final tile = Container(
              height: _queueTileHeight,
              margin: const EdgeInsets.symmetric(vertical: 2),
              decoration: BoxDecoration(
                color: active ? scheme.primary.withValues(alpha: .08) : null,
                borderRadius: BorderRadius.circular(14),
              ),
              clipBehavior: Clip.antiAlias,
              child: Material(
                type: MaterialType.transparency,
                child: ListTile(
                  dense: true,
                  minVerticalPadding: 0,
                  selected: active,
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
                              '${index + 1}',
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.labelMedium
                                  ?.copyWith(
                                    color: active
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
                      color: active ? scheme.primary : scheme.onSurface,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  subtitle: Text(
                    sourceLabel == null
                        ? song.artist
                        : '${song.artist} · $sourceLabel',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: active
                          ? scheme.primary.withValues(alpha: .78)
                          : scheme.onSurfaceVariant,
                    ),
                  ),
                  trailing: active
                      ? Icon(
                          player.isPlaying
                              ? Icons.equalizer_rounded
                              : Icons.pause_rounded,
                          size: 18,
                          color: scheme.primary,
                        )
                      : null,
                  onTap: () {
                    final dismiss = widget.dismiss;
                    if (dismiss != null) {
                      dismiss();
                    } else {
                      Navigator.of(widget.sheetContext).pop();
                    }
                    if (fm != null) {
                      player.playPersonalFmSong(fm);
                    } else {
                      player.playSong(song, queue: songs);
                    }
                  },
                ),
              ),
            );
            if (!dismissible) return tile;
            return Dismissible(
              key: fm == null
                  ? ValueKey('queue-${song.hash}-$index')
                  : ValueKey(fm),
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
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(
                  Icons.delete_outline_rounded,
                  color: scheme.onErrorContainer,
                ),
              ),
              onDismissed: fm == null ? (_) => widget.onRemove(index) : null,
              child: tile,
            );
          },
        );
      },
    );
  }
}
