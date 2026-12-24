import 'package:flutter/material.dart';

import '../../controllers/player_controller.dart';
import '../../models/music_models.dart';
import 'audio_quality_sheet.dart';
import 'player_page_actions.dart';

/// 与控制行核心按钮同行的用户快捷动作。
///
/// 每个动作占固定槽位，编辑态的边框不会额外撑宽控制行。
class PlayerQuickActionBar extends StatelessWidget {
  const PlayerQuickActionBar({
    super.key,
    required this.actions,
    required this.player,
    required this.size,
    required this.color,
    required this.onQualitySelected,
    this.editing = false,
  });

  final List<PlayerAction> actions;
  final PlayerController player;
  final double size;
  final Color color;
  final bool editing;
  final ValueChanged<AudioQuality> onQualitySelected;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final action in actions)
          _QuickActionSlot(
            key: ValueKey(action.id),
            action: action,
            player: player,
            size: size,
            color: color,
            editing: editing,
            onQualitySelected: onQualitySelected,
          ),
      ],
    );
  }
}

class _QuickActionSlot extends StatelessWidget {
  const _QuickActionSlot({
    super.key,
    required this.action,
    required this.player,
    required this.size,
    required this.color,
    required this.editing,
    required this.onQualitySelected,
  });

  final PlayerAction action;
  final PlayerController player;
  final double size;
  final Color color;
  final bool editing;
  final ValueChanged<AudioQuality> onQualitySelected;

  Widget _button(Widget content, {Color? foreground}) => IconButton(
    tooltip: action.tooltipFor(player),
    color: foreground ?? color.withValues(alpha: .82),
    iconSize: 22,
    padding: EdgeInsets.zero,
    onPressed: editing ? null : action.onTap,
    icon: content,
  );

  @override
  Widget build(BuildContext context) {
    final button = switch (action.id) {
      PlayerActionId.audioQuality => AudioQualityMenuButton(
        selected: player.audioQuality,
        playing: player.playbackQuality,
        enabled: !editing,
        onSelected: onQualitySelected,
      ),
      PlayerActionId.playbackSpeed => _button(
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            player.playbackSpeedLabel.replaceFirst('x', '×'),
            style: TextStyle(
              color: color.withValues(alpha: editing ? .55 : .82),
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
      PlayerActionId.sleepTimer => ValueListenableBuilder<SleepTimerUiState>(
        valueListenable: player.sleepTimerUiListenable,
        builder: (context, state, _) => _button(
          Icon(state.active ? Icons.timer_rounded : action.iconFor(player)),
          foreground: state.active
              ? Theme.of(context).colorScheme.primary
              : null,
        ),
      ),
      _ => _button(Icon(action.iconFor(player))),
    };
    return Container(
      key: editing
          ? Key('player-quick-action-edit-frame-${action.id.name}')
          : null,
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: editing
          ? BoxDecoration(
              color: Colors.white.withValues(alpha: .08),
              borderRadius: BorderRadius.circular(9),
              border: Border.all(color: Colors.white.withValues(alpha: .55)),
            )
          : null,
      child: SizedBox.expand(child: button),
    );
  }
}
