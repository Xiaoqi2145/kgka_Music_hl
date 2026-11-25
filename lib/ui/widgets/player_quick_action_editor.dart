import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../controllers/player_page_layout_controller.dart';
import '../../models/music_models.dart';
import 'player_page_actions.dart';

/// 播放页内快捷动作编辑器（D4）。
///
/// 播放页控制行作为即时预览，编辑面板内的内容可独立滚动。
class PlayerQuickActionEditor extends StatelessWidget {
  const PlayerQuickActionEditor({
    super.key,
    required this.all,
    required this.draft,
    required this.resolution,
    required this.player,
    required this.song,
    required this.onChanged,
    required this.onCommit,
    required this.onCancel,
    required this.onReset,
    required this.availableSize,
    required this.landscape,
    required this.saving,
  });

  final List<PlayerAction> all;
  final List<PlayerActionId> draft;
  final QuickActionResolution resolution;
  final PlayerController player;
  final Song song;
  final ValueChanged<List<PlayerActionId>> onChanged;
  final VoidCallback onCommit;
  final VoidCallback onCancel;
  final VoidCallback onReset;
  final Size availableSize;
  final bool landscape;
  final bool saving;

  @override
  Widget build(BuildContext context) {
    final byId = <PlayerActionId, PlayerAction>{
      for (final action in all) action.id: action,
    };
    final selected = draft.toSet();
    final hints = <PlayerActionId, String>{};
    for (final action in all) {
      final hint = action.hintFor(player, song);
      if (hint != null && hint.isNotEmpty) hints[action.id] = hint;
    }
    final ordered = <PlayerAction>[
      for (final id in draft)
        if (byId[id] != null) byId[id]!,
    ];
    final candidates = <PlayerAction>[
      for (final id in kEditableActionIds)
        if (!selected.contains(id) && byId[id] != null) byId[id]!,
    ];
    final shown = resolution.actions.map((action) => action.id).toSet();
    final compact = landscape && availableSize.height < 500;
    final split = compact && availableSize.width >= 520;
    final bottomInset = landscape
        ? (availableSize.height >= 300 ? 146.0 : 68.0)
        : 190.0;
    final height = math.min(
      availableSize.height * (compact ? .70 : .6),
      math.max(0.0, availableSize.height - bottomInset - 8),
    );
    final fullHeight = height < 144;
    final panelHeight = fullHeight ? availableSize.height - 8 : height;
    final overflow = resolution.overflow.map((action) => action.id).toSet();
    final statuses = {
      for (final action in ordered)
        action.id:
            hints[action.id] ??
            (shown.contains(action.id)
                ? '当前显示'
                : !landscape && action.id == PlayerActionId.lyricPicker
                ? '当前可在歌词页更换'
                : overflow.contains(action.id)
                ? '在「更多」中'
                : '当前不可用'),
    };

    void reorder(int oldIndex, int newIndex) {
      final next = [...draft];
      final moved = next.removeAt(oldIndex);
      next.insert(newIndex.clamp(0, next.length), moved);
      onChanged(next);
    }

    void remove(PlayerActionId id) => onChanged([...draft]..remove(id));
    void add(PlayerActionId id) => onChanged([...draft, id]);

    final editing = split
        ? _CompactEditorBody(
            ordered: ordered,
            candidates: candidates,
            hints: hints,
            shown: shown,
            statuses: statuses,
            player: player,
            onReorder: reorder,
            onRemove: remove,
            onAdd: add,
          )
        : _EditorSections(
            ordered: ordered,
            candidates: candidates,
            hints: hints,
            shown: shown,
            statuses: statuses,
            player: player,
            compact: compact,
            onReorder: reorder,
            onRemove: remove,
            onAdd: add,
          );

    return Positioned(
      left: compact ? 10 : 12,
      right: compact ? 10 : 12,
      bottom: fullHeight ? 4 : bottomInset,
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: panelHeight, maxWidth: 760),
          child: Material(
            color: const Color(0xFF14171C),
            elevation: 18,
            shadowColor: Colors.black54,
            borderRadius: BorderRadius.circular(12),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 12 : 16,
                    compact ? 6 : 12,
                    compact ? 6 : 8,
                    compact ? 0 : 4,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '编辑快捷动作',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: compact ? 14 : 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: saving ? null : onCancel,
                        child: const Text('取消'),
                      ),
                      const SizedBox(width: 4),
                      FilledButton(
                        onPressed: saving ? null : onCommit,
                        child: Text(saving ? '保存中' : '完成'),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: EdgeInsets.symmetric(horizontal: compact ? 12 : 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          !landscape
                              ? '快捷动作在横屏时显示'
                              : resolution.show
                              ? '控制行预览'
                              : '当前窗口内，快捷动作在「更多」中',
                          style: const TextStyle(
                            color: Colors.white60,
                            fontSize: 12,
                          ),
                        ),
                      ),
                      if (resolution.show)
                        Text(
                          '${shown.length}/${resolution.maxSlots}',
                          style: const TextStyle(
                            color: Colors.white70,
                            fontSize: 12,
                          ),
                        ),
                    ],
                  ),
                ),
                SizedBox(height: compact ? 4 : 8),
                Expanded(
                  child: IgnorePointer(ignoring: saving, child: editing),
                ),
                const Divider(height: 1, color: Colors.white12),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: compact ? 0 : 2,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: saving ? null : onReset,
                      icon: const Icon(Icons.restart_alt_rounded, size: 18),
                      label: const Text('恢复默认'),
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
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                color: Colors.white70,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          if (trailing != null)
            Text(
              trailing!,
              style: const TextStyle(color: Colors.white38, fontSize: 11),
            ),
        ],
      ),
    );
  }
}

class _EditorSections extends StatelessWidget {
  const _EditorSections({
    required this.ordered,
    required this.candidates,
    required this.hints,
    required this.shown,
    required this.statuses,
    required this.player,
    required this.compact,
    required this.onReorder,
    required this.onRemove,
    required this.onAdd,
  });

  final List<PlayerAction> ordered;
  final List<PlayerAction> candidates;
  final Map<PlayerActionId, String> hints;
  final Set<PlayerActionId> shown;
  final Map<PlayerActionId, String> statuses;
  final PlayerController player;
  final bool compact;
  final void Function(int oldIndex, int newIndex) onReorder;
  final ValueChanged<PlayerActionId> onRemove;
  final ValueChanged<PlayerActionId> onAdd;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SectionTitle(title: '已选动作', trailing: '拖动排序'),
          if (ordered.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                '点击下方动作加入控制行',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            )
          else
            _SelectedActions(
              ordered: ordered,
              shown: shown,
              statuses: statuses,
              player: player,
              onReorder: onReorder,
              onRemove: onRemove,
            ),
          SizedBox(height: compact ? 4 : 10),
          const _SectionTitle(title: '可添加'),
          _CandidatePanel(
            candidates: candidates,
            hints: hints,
            height: compact ? 82 : 120,
            onAdd: onAdd,
          ),
        ],
      ),
    );
  }
}

class _CompactEditorBody extends StatelessWidget {
  const _CompactEditorBody({
    required this.ordered,
    required this.candidates,
    required this.hints,
    required this.shown,
    required this.statuses,
    required this.player,
    required this.onReorder,
    required this.onRemove,
    required this.onAdd,
  });

  final List<PlayerAction> ordered;
  final List<PlayerAction> candidates;
  final Map<PlayerActionId, String> hints;
  final Set<PlayerActionId> shown;
  final Map<PlayerActionId, String> statuses;
  final PlayerController player;
  final void Function(int oldIndex, int newIndex) onReorder;
  final ValueChanged<PlayerActionId> onRemove;
  final ValueChanged<PlayerActionId> onAdd;

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          flex: 5,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 8, 4),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const _SectionTitle(title: '已选动作', trailing: '拖动排序'),
                  if (ordered.isEmpty)
                    const Text(
                      '点击右侧动作加入控制行',
                      style: TextStyle(color: Colors.white54, fontSize: 12),
                    )
                  else
                    _SelectedActions(
                      ordered: ordered,
                      shown: shown,
                      statuses: statuses,
                      player: player,
                      onReorder: onReorder,
                      onRemove: onRemove,
                    ),
                ],
              ),
            ),
          ),
        ),
        const VerticalDivider(width: 1, color: Colors.white12),
        Expanded(
          flex: 6,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 12, 4),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const _SectionTitle(title: '可添加'),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      for (final action in candidates)
                        _CandidateChip(
                          action: action,
                          hint: hints[action.id],
                          onPressed: () => onAdd(action.id),
                          compact: true,
                        ),
                      if (candidates.isEmpty)
                        const Text(
                          '全部动作都已加入',
                          style: TextStyle(color: Colors.white54, fontSize: 12),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SelectedActions extends StatelessWidget {
  const _SelectedActions({
    required this.ordered,
    required this.shown,
    required this.statuses,
    required this.player,
    required this.onReorder,
    required this.onRemove,
  });

  final List<PlayerAction> ordered;
  final Set<PlayerActionId> shown;
  final Map<PlayerActionId, String> statuses;
  final PlayerController player;
  final void Function(int oldIndex, int newIndex) onReorder;
  final ValueChanged<PlayerActionId> onRemove;

  @override
  Widget build(BuildContext context) {
    return ReorderableListView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      buildDefaultDragHandles: false,
      itemCount: ordered.length,
      onReorderItem: onReorder,
      itemBuilder: (context, index) {
        final action = ordered[index];
        final dimmed = !shown.contains(action.id);
        return Container(
          key: ValueKey('draft-${action.id.name}'),
          margin: const EdgeInsets.only(bottom: 4),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: .05),
            borderRadius: BorderRadius.circular(8),
          ),
          child: ListTile(
            dense: true,
            minLeadingWidth: 20,
            contentPadding: const EdgeInsets.only(left: 10, right: 2),
            leading: Icon(
              action.iconFor(player),
              size: 20,
              color: dimmed ? Colors.white38 : Colors.white,
            ),
            title: Text(
              action.label,
              style: TextStyle(
                color: dimmed ? Colors.white54 : Colors.white,
                fontSize: 13,
              ),
            ),
            subtitle: Text(
              statuses[action.id]!,
              style: const TextStyle(color: Colors.white60, fontSize: 11),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: '移除 ${action.label}',
                  icon: const Icon(
                    Icons.close_rounded,
                    size: 18,
                    color: Colors.white70,
                  ),
                  onPressed: () => onRemove(action.id),
                ),
                ReorderableDragStartListener(
                  index: index,
                  child: const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(
                      Icons.drag_handle_rounded,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CandidatePanel extends StatelessWidget {
  const _CandidatePanel({
    required this.candidates,
    required this.hints,
    required this.height,
    required this.onAdd,
  });

  final List<PlayerAction> candidates;
  final Map<PlayerActionId, String> hints;
  final double height;
  final ValueChanged<PlayerActionId> onAdd;

  @override
  Widget build(BuildContext context) {
    if (candidates.isEmpty) {
      return const Text(
        '全部动作都已加入',
        style: TextStyle(color: Colors.white54, fontSize: 12),
      );
    }
    return SizedBox(
      height: height,
      child: SingleChildScrollView(
        child: Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final action in candidates)
              _CandidateChip(
                action: action,
                hint: hints[action.id],
                onPressed: () => onAdd(action.id),
              ),
          ],
        ),
      ),
    );
  }
}

class _CandidateChip extends StatelessWidget {
  const _CandidateChip({
    required this.action,
    required this.hint,
    required this.onPressed,
    this.compact = false,
  });

  final PlayerAction action;
  final String? hint;
  final VoidCallback onPressed;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final hintText = hint;
    return Tooltip(
      message: hintText ?? '加入控制行',
      child: Material(
        key: Key('quick-action-candidate-${action.id.name}'),
        color: Colors.white.withValues(alpha: .08),
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 7 : 10,
              vertical: compact ? 5 : 7,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.add_rounded,
                  size: compact ? 14 : 16,
                  color: hintText == null ? Colors.white : Colors.white54,
                ),
                SizedBox(width: compact ? 4 : 5),
                Flexible(
                  child: Text(
                    hintText == null
                        ? action.label
                        : '${action.label} · $hintText',
                    style: TextStyle(
                      color: hintText == null ? Colors.white : Colors.white54,
                      fontSize: compact ? 11 : 12,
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
}
