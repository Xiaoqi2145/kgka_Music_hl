import 'package:flutter/material.dart';

import '../../controllers/theme_controller.dart';
import '../widgets/toast.dart';
import '../widgets/cropped_background_image.dart';
import 'background_crop_page.dart';

/// 个性化设置页面：全局皮肤配色 + 自定义背景图。
class PersonalizationSettingsPage extends StatefulWidget {
  const PersonalizationSettingsPage({super.key, required this.themeController});

  final ThemeController themeController;

  @override
  State<PersonalizationSettingsPage> createState() =>
      _PersonalizationSettingsPageState();
}

class _PersonalizationSettingsPageState
    extends State<PersonalizationSettingsPage> {
  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('个性化')),
      body: AnimatedBuilder(
        animation: widget.themeController,
        builder: (context, _) {
          final tc = widget.themeController;
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            children: [
              // ===== 配色方案 =====
              _SectionHeader(title: '配色方案'),
              const SizedBox(height: 8),
              _SettingsCard(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
                    child: Wrap(
                      spacing: 14,
                      runSpacing: 14,
                      children: ThemeController.presetColors.map((preset) {
                        final selected = tc.seedColor == preset.color;
                        return _ColorDot(
                          color: preset.color,
                          label: preset.name,
                          selected: selected,
                          onTap: () => tc.setSeedColor(preset.color),
                        );
                      }).toList(),
                    ),
                  ),
                  if (tc.backgroundImagePath != null) ...[
                    const _SettingsDivider(),
                    _SettingsSwitchTile(
                      icon: Icons.palette_outlined,
                      iconColor: colorScheme.primary,
                      title: '跟随壁纸配色',
                      subtitle: tc.analyzingBackground
                          ? '正在分析裁切区域…'
                          : !tc.backgroundEnabled
                          ? '背景已关闭，当前使用手动配色'
                          : tc.suggestedColors.isEmpty
                          ? '未找到合适的颜色，使用手动配色'
                          : '自动使用首选色，点选色块可固定配色',
                      value: tc.followBackground,
                      onChanged: tc.setFollowBackground,
                    ),
                    if (tc.suggestedColors.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                        child: Wrap(
                          spacing: 14,
                          runSpacing: 12,
                          children: [
                            for (final (index, color)
                                in tc.suggestedColors.indexed)
                              _ColorDot(
                                color: color,
                                label: index == 0 ? '首选色' : '推荐 ${index + 1}',
                                selected: tc.seedColor == color,
                                onTap: () => tc.setSeedColor(color),
                              ),
                          ],
                        ),
                      ),
                  ],
                  if (tc.hasCustomSeedColor || tc.followBackground) ...[
                    const _SettingsDivider(),
                    _SettingsTile(
                      icon: Icons.refresh_rounded,
                      iconColor: colorScheme.primary,
                      title: '恢复默认配色',
                      onTap: () => tc.setSeedColor(const Color(0xFF1478FF)),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 24),
              // ===== 自定义背景图 =====
              _SectionHeader(
                title: '全局背景',
                trailing: tc.backgroundImagePath == null
                    ? '未设置'
                    : tc.backgroundEnabled
                    ? '已启用'
                    : '已关闭',
              ),
              const SizedBox(height: 8),
              if (tc.backgroundError)
                const ListTile(
                  leading: Icon(Icons.broken_image_outlined),
                  title: Text('背景图片无法读取，已恢复默认背景，请重新选择图片。'),
                ),
              if (tc.backgroundImagePath != null) ...[
                _BackgroundPreviewCard(
                  imagePath: tc.backgroundImagePath!,
                  crop: tc.backgroundCrop,
                  opacity: tc.backgroundOpacity,
                  blur: tc.backgroundBlur,
                  onTap: () => _showPreview(context, tc),
                ),
                const SizedBox(height: 12),
              ],
              _SettingsCard(
                children: [
                  _SettingsSwitchTile(
                    icon: Icons.image_rounded,
                    iconColor: colorScheme.primary,
                    title: '启用自定义背景',
                    subtitle: '在所有页面下方显示背景图',
                    value: tc.backgroundEnabled,
                    onChanged: tc.backgroundImagePath == null
                        ? null
                        : (value) => tc.setBackgroundEnabled(value),
                  ),
                  const _SettingsDivider(),
                  _SettingsTile(
                    icon: Icons.add_photo_alternate_rounded,
                    iconColor: colorScheme.primary,
                    title: tc.backgroundImagePath == null ? '选择背景图' : '更换背景图',
                    subtitle: '选择后进入裁切，不会拉伸变形',
                    onTap: _pickImage,
                  ),
                  if (tc.backgroundImagePath != null) ...[
                    const _SettingsDivider(),
                    _SettingsTile(
                      icon: Icons.crop_rounded,
                      iconColor: colorScheme.primary,
                      title: '重新裁切',
                      subtitle: '拖动裁切框或锁定常用比例',
                      onTap: _recropImage,
                    ),
                    const _SettingsDivider(),
                    _BackgroundSlider(
                      icon: Icons.opacity_rounded,
                      title: '背景可见度',
                      valueLabel: '${(tc.backgroundOpacity * 100).round()}%',
                      value: tc.backgroundOpacity,
                      min: 0,
                      max: .8,
                      divisions: 80,
                      onChanged: tc.setBackgroundOpacity,
                    ),
                    const _SettingsDivider(),
                    _BackgroundSlider(
                      icon: Icons.blur_on_rounded,
                      title: '背景模糊',
                      valueLabel: tc.backgroundBlur == 0
                          ? '关闭'
                          : '${tc.backgroundBlur.round()}',
                      value: tc.backgroundBlur,
                      min: 0,
                      max: 24,
                      divisions: 24,
                      onChanged: tc.setBackgroundBlur,
                    ),
                    const _SettingsDivider(),
                    _SettingsTile(
                      icon: Icons.visibility_rounded,
                      iconColor: colorScheme.primary,
                      title: '全屏预览',
                      subtitle: '查看页面内容叠加后的效果',
                      onTap: () => _showPreview(context, tc),
                    ),
                    const _SettingsDivider(),
                    _SettingsTile(
                      icon: Icons.delete_outline_rounded,
                      iconColor: colorScheme.error,
                      title: '移除背景图',
                      titleColor: colorScheme.error,
                      onTap: _confirmRemove,
                    ),
                  ],
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Future<void> _pickImage() async {
    final controller = widget.themeController;
    String? candidatePath;
    try {
      candidatePath = await widget.themeController.pickBackgroundImage();
      if (!mounted) return;
      if (candidatePath == null) return;
      final crop = await Navigator.of(context).push<BackgroundCrop>(
        MaterialPageRoute(
          builder: (_) => BackgroundCropPage(
            opacity: widget.themeController.backgroundOpacity,
            blur: widget.themeController.backgroundBlur,
            imagePath: candidatePath!,
            initialCrop: BackgroundCrop.full,
          ),
          fullscreenDialog: true,
        ),
      );
      if (!mounted) return;
      if (crop == null) return;
      await widget.themeController.applyBackgroundImage(candidatePath, crop);
      if (mounted && !controller.backgroundError) Toast.success('背景图已更新');
    } catch (error) {
      if (!mounted) return;
      Toast.error('选择图片失败：$error');
    } finally {
      if (candidatePath != null &&
          candidatePath != controller.backgroundImagePath) {
        await controller.discardBackgroundImage(candidatePath);
      }
    }
  }

  Future<void> _recropImage() async {
    final path = widget.themeController.backgroundImagePath;
    if (path == null) return;
    final crop = await Navigator.of(context).push<BackgroundCrop>(
      MaterialPageRoute(
        builder: (_) => BackgroundCropPage(
          opacity: widget.themeController.backgroundOpacity,
          blur: widget.themeController.backgroundBlur,
          imagePath: path,
          initialCrop: widget.themeController.backgroundCrop,
        ),
        fullscreenDialog: true,
      ),
    );
    if (crop != null) {
      await widget.themeController.setBackgroundCrop(crop);
      if (mounted && !widget.themeController.backgroundError) {
        Toast.success('裁切区域已更新');
      }
    }
  }

  void _showPreview(BuildContext context, ThemeController controller) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => _FullBackgroundPreview(
          imagePath: controller.backgroundImagePath!,
          crop: controller.backgroundCrop,
          opacity: controller.backgroundOpacity,
          blur: controller.backgroundBlur,
        ),
        fullscreenDialog: true,
      ),
    );
  }

  Future<void> _confirmRemove() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除背景图'),
        content: const Text('确定要移除自定义背景图吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.themeController.clearBackgroundImage();
      if (mounted) Toast.success('已移除背景图');
    }
  }
}

// ===== 颜色选择圆点 =====

class _ColorDot extends StatelessWidget {
  const _ColorDot({
    required this.color,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: selected
                  ? Border.all(
                      color: Theme.of(context).colorScheme.onSurface,
                      width: 3,
                    )
                  : null,
              boxShadow: [
                BoxShadow(
                  color: color.withValues(alpha: .35),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: selected
                ? Icon(
                    Icons.check_rounded,
                    color: color.computeLuminance() > .179
                        ? Colors.black
                        : Colors.white,
                    size: 24,
                  )
                : null,
          ),
          const SizedBox(height: 6),
          Text(
            label,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              fontWeight: selected ? FontWeight.w800 : FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

// ===== 背景参数滑块 =====

class _BackgroundSlider extends StatefulWidget {
  const _BackgroundSlider({
    required this.icon,
    required this.title,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;

  @override
  State<_BackgroundSlider> createState() => _BackgroundSliderState();
}

class _BackgroundSliderState extends State<_BackgroundSlider> {
  late double _current;

  @override
  void initState() {
    super.initState();
    _current = widget.value.clamp(widget.min, widget.max);
  }

  @override
  void didUpdateWidget(covariant _BackgroundSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value ||
        oldWidget.min != widget.min ||
        oldWidget.max != widget.max) {
      _current = widget.value.clamp(widget.min, widget.max);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Row(
        children: [
          SizedBox(
            width: 32,
            child: Icon(widget.icon, size: 22, color: colorScheme.primary),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Text(
                      widget.title,
                      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      widget.valueLabel,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: colorScheme.primary,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Slider(
                  value: _current,
                  min: widget.min,
                  max: widget.max,
                  divisions: widget.divisions,
                  label: widget.valueLabel,
                  onChanged: (v) => setState(() => _current = v),
                  onChangeEnd: widget.onChanged,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ===== 背景预览卡片 =====

class _BackgroundPreviewCard extends StatelessWidget {
  const _BackgroundPreviewCard({
    required this.imagePath,
    required this.crop,
    required this.opacity,
    required this.blur,
    required this.onTap,
  });

  final String imagePath;
  final BackgroundCrop crop;
  final double opacity;
  final double blur;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(14),
          child: SizedBox(
            height: 220,
            child: Stack(
              children: [
                Positioned.fill(
                  child: WallpaperSurface(
                    path: imagePath,
                    crop: crop,
                    opacity: opacity,
                    blur: blur,
                  ),
                ),
                Positioned(
                  left: 16,
                  top: 16,
                  child: _PreviewChip(icon: Icons.crop_rounded, label: '已裁切'),
                ),
                Positioned(
                  right: 12,
                  top: 16,
                  child: _PreviewChip(
                    icon: Icons.visibility_rounded,
                    label: '实时预览',
                  ),
                ),
                Positioned(
                  left: 16,
                  right: 16,
                  bottom: 14,
                  child: Text(
                    '背景可见度 ${(opacity * 100).round()}%'
                    '${blur > 0 ? ' · 模糊 ${blur.round()}' : ''}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      shadows: const [
                        Shadow(color: Colors.black54, blurRadius: 6),
                      ],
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

class _PreviewChip extends StatelessWidget {
  const _PreviewChip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: .48),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, color: Colors.white, size: 15),
            const SizedBox(width: 5),
            Text(
              label,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Colors.white,
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ===== 全屏背景预览 =====

class _FullBackgroundPreview extends StatelessWidget {
  const _FullBackgroundPreview({
    required this.imagePath,
    required this.crop,
    required this.opacity,
    required this.blur,
  });

  final String imagePath;
  final BackgroundCrop crop;
  final double opacity;
  final double blur;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      extendBodyBehindAppBar: true,
      backgroundColor: Colors.transparent,
      appBar: AppBar(
        title: const Text('背景预览'),
        backgroundColor: Colors.transparent,
      ),
      body: Stack(
        children: [
          Positioned.fill(
            child: WallpaperSurface(
              path: imagePath,
              crop: crop,
              opacity: opacity,
              blur: blur,
            ),
          ),
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: colorScheme.surface.withValues(alpha: .78),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(
                        color: Colors.white.withValues(alpha: .16),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '背景可见度 ${(opacity * 100).round()}%'
                            '${blur > 0 ? ' · 模糊 ${blur.round()}' : ''}',
                            style: Theme.of(context).textTheme.titleMedium
                                ?.copyWith(fontWeight: FontWeight.w800),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            '图片按裁切区域等比铺满窗口，旋转或缩放窗口时不会变形。',
                            style: Theme.of(context).textTheme.bodyMedium
                                ?.copyWith(color: colorScheme.onSurfaceVariant),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ===== Shared widgets (mirrors settings_page.dart style) =====

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title, this.trailing});

  final String title;
  final String? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              title,
              style: Theme.of(context).textTheme.labelLarge?.copyWith(
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w800,
                letterSpacing: 0.8,
              ),
            ),
          ),
          if (trailing != null)
            Text(
              trailing!,
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }
}

class _SettingsCard extends StatelessWidget {
  const _SettingsCard({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainer,
        borderRadius: BorderRadius.circular(14),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(14),
        child: Column(children: children),
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  const _SettingsTile({
    required this.icon,
    required this.title,
    this.iconColor,
    this.titleColor,
    this.subtitle,
    this.onTap,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final Color? titleColor;
  final String? subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            SizedBox(
              width: 32,
              child: Icon(
                icon,
                size: 22,
                color: iconColor ?? colorScheme.primary,
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                      color: titleColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (onTap != null)
              Icon(
                Icons.chevron_right_rounded,
                size: 20,
                color: colorScheme.outline,
              ),
          ],
        ),
      ),
    );
  }
}

class _SettingsSwitchTile extends StatelessWidget {
  const _SettingsSwitchTile({
    required this.icon,
    required this.title,
    required this.value,
    required this.onChanged,
    this.iconColor,
    this.subtitle,
  });

  final IconData icon;
  final Color? iconColor;
  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          SizedBox(
            width: 32,
            child: Icon(
              icon,
              size: 22,
              color: iconColor ?? colorScheme.primary,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: Theme.of(
                    context,
                  ).textTheme.bodyLarge?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _SettingsDivider extends StatelessWidget {
  const _SettingsDivider();

  @override
  Widget build(BuildContext context) {
    return Divider(
      height: 1,
      indent: 62,
      color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: .4),
    );
  }
}
