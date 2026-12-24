import 'package:flutter/material.dart';

import '../../models/music_models.dart';

extension AudioQualityPresentation on AudioQuality {
  String get tierName => switch (this) {
    AudioQuality.standard => '标准',
    AudioQuality.high => '高品质',
    AudioQuality.lossless => '无损',
  };

  String get tierCode => switch (this) {
    AudioQuality.standard => 'SD',
    AudioQuality.high => 'HQ',
    AudioQuality.lossless => 'SQ',
  };
}

class AudioQualityBadge extends StatelessWidget {
  const AudioQualityBadge({super.key, required this.quality});

  final AudioQuality quality;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final tint = switch (quality) {
      AudioQuality.standard => colors.onSurfaceVariant,
      AudioQuality.high =>
        dark ? const Color(0xFFD0B3FF) : const Color(0xFF6545A7),
      AudioQuality.lossless =>
        dark ? const Color(0xFF8DC5FF) : const Color(0xFF245E9A),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Color.alphaBlend(tint.withValues(alpha: .1), colors.surface),
        border: Border.all(color: tint.withValues(alpha: .45)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        child: Text(
          quality.tierCode,
          style: TextStyle(
            color: tint,
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class AudioQualityMenuButton extends StatelessWidget {
  const AudioQualityMenuButton({
    super.key,
    required this.selected,
    required this.enabled,
    this.playing,
    required this.onSelected,
  });

  final AudioQuality selected;
  final bool enabled;
  final AudioQuality? playing;
  final ValueChanged<AudioQuality> onSelected;

  @override
  Widget build(BuildContext context) {
    return MenuAnchor(
      alignmentOffset: const Offset(0, 6),
      style: MenuStyle(
        minimumSize: const WidgetStatePropertyAll(Size(216, 0)),
        shape: WidgetStatePropertyAll(
          RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
        ),
        padding: const WidgetStatePropertyAll(EdgeInsets.all(8)),
      ),
      menuChildren: [
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
          child: Text('播放音质', style: Theme.of(context).textTheme.titleSmall),
        ),
        for (final quality in AudioQuality.values)
          MenuItemButton(
            style: MenuItemButton.styleFrom(padding: EdgeInsets.zero),
            onPressed: () => onSelected(quality),
            child: _QualityOption(
              quality: quality,
              selected: quality == selected,
            ),
          ),
      ],
      builder: (context, controller, _) => IconButton(
        tooltip: '音质 · ${(playing ?? selected).tierName}',
        padding: EdgeInsets.zero,
        onPressed: enabled
            ? () => controller.isOpen ? controller.close() : controller.open()
            : null,
        icon: ExcludeSemantics(
          child: AudioQualityBadge(quality: playing ?? selected),
        ),
      ),
    );
  }
}

Future<AudioQuality?> showAudioQualitySheet({
  required BuildContext context,
  required AudioQuality selected,
  String title = '选择音质',
  String? subtitle,
}) {
  return showModalBottomSheet<AudioQuality>(
    context: context,
    isScrollControlled: true,
    constraints: BoxConstraints(
      maxHeight: MediaQuery.sizeOf(context).height * .9,
    ),
    showDragHandle: true,
    backgroundColor: Theme.of(context).colorScheme.surface,
    builder: (sheetContext) {
      final colorScheme = Theme.of(sheetContext).colorScheme;
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(
                    sheetContext,
                  ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w900),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: Theme.of(sheetContext).textTheme.bodyMedium
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
                const SizedBox(height: 12),
                Material(
                  color: colorScheme.surfaceContainer,
                  borderRadius: BorderRadius.circular(16),
                  clipBehavior: Clip.antiAlias,
                  child: Column(
                    children: [
                      for (final quality in AudioQuality.values)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(8),
                            onTap: () =>
                                Navigator.of(sheetContext).pop(quality),
                            child: _QualityOption(
                              quality: quality,
                              selected: quality == selected,
                            ),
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

class _QualityOption extends StatelessWidget {
  const _QualityOption({required this.quality, required this.selected});

  final AudioQuality quality;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      selected: selected,
      child: Container(
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? colors.secondaryContainer : null,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            Expanded(
              child: Text(
                quality.tierName,
                style: theme.textTheme.bodyLarge?.copyWith(
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected
                      ? colors.onSecondaryContainer
                      : colors.onSurface,
                ),
              ),
            ),
            const SizedBox(width: 8),
            AudioQualityBadge(quality: quality),
            const SizedBox(width: 8),
            SizedBox(
              width: 20,
              child: selected
                  ? Icon(
                      Icons.check_rounded,
                      size: 18,
                      color: colors.onSecondaryContainer,
                    )
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}
