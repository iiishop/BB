import 'package:flutter/material.dart';
import 'package:flutter/widget_previews.dart';

import '../../app.dart';

@Preview(name: '可见范围', group: 'BB Wave 1', size: Size(390, 180))
Widget spaceVisibilityPreview() => Material(
  child: SpaceVisibilityMenu(value: 'followers', onChanged: (_) {}),
);

const _visibilityOptions = {
  'public': (Icons.public_rounded, '公开', '所有人都可以看到'),
  'private': (Icons.lock_outline_rounded, '仅自己', '只有你可以看到'),
  'followers': (Icons.people_outline_rounded, '仅粉丝', '关注你的人可以看到'),
};

class SpaceVisibilityMenu extends StatelessWidget {
  const SpaceVisibilityMenu({
    super.key,
    required this.value,
    required this.onChanged,
    this.iconOnly = false,
  });

  final String value;
  final ValueChanged<String>? onChanged;
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final (icon, title, _) = _visibilityOptions[value]!;
    return PopupMenuButton<String>(
      enabled: onChanged != null,
      position: PopupMenuPosition.under,
      tooltip: '可见范围',
      initialValue: value,
      onSelected: onChanged,
      icon: iconOnly ? Icon(icon, size: 20) : null,
      itemBuilder: (context) => [
        for (final entry in _visibilityOptions.entries)
          PopupMenuItem(
            value: entry.key,
            child: ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(entry.value.$1),
              title: Text(entry.value.$2),
              subtitle: Text(entry.value.$3),
            ),
          ),
      ],
      child: iconOnly
          ? null
          : DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: AppColors.border),
                borderRadius: BorderRadius.circular(AppRadius.field),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.smPlus,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: AppSpacing.xxl),
                  child: Row(
                    children: [
                      Icon(icon, size: 18),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(child: Text(title)),
                      const Icon(Icons.chevron_right_rounded),
                    ],
                  ),
                ),
              ),
            ),
    );
  }
}

String spaceVisibilityLabel(String value) => _visibilityOptions[value]!.$2;

/// Uses the same labels and descriptions as the compose and detail picker.
class SpaceVisibilityOptions extends StatelessWidget {
  const SpaceVisibilityOptions({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final String value;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.xs,
      0,
      AppSpacing.xs,
      AppSpacing.xs,
    ),
    child: Column(
      children: [
        for (final option in const ['public', 'followers', 'private'])
          _option(option),
      ],
    ),
  );

  Widget _option(String option) {
    final (icon, title, description) = _visibilityOptions[option]!;
    final selected = value == option;
    return ListTile(
      selected: selected,
      selectedTileColor: AppColors.accentSoft,
      selectedColor: AppColors.accentDeep,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.field),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      minTileHeight: 48,
      leading: Icon(icon, size: 18),
      title: Text(title),
      subtitle: Text(description),
      trailing: selected ? const Icon(Icons.check_rounded, size: 18) : null,
      onTap: () => onChanged(option),
    );
  }
}

class SpaceVisibilityBadge extends StatelessWidget {
  const SpaceVisibilityBadge({super.key, required this.value});

  final String value;

  @override
  Widget build(BuildContext context) {
    final (icon, title, _) = _visibilityOptions[value]!;
    final duration = AppMotion.duration(
      context,
      AppMotion.state,
      allowReducedFade: true,
    );
    return AnimatedSwitcher(
      duration: duration,
      layoutBuilder: (current, previous) => Stack(
        alignment: Alignment.center,
        children: [
          for (final child in previous)
            Positioned.fill(
              child: ExcludeSemantics(
                child: FittedBox(fit: BoxFit.none, child: child),
              ),
            ),
          ?current,
        ],
      ),
      child: _badge(icon, title),
    );
  }

  Widget _badge(IconData icon, String title) => DecoratedBox(
    key: ValueKey(value),
    decoration: BoxDecoration(
      border: Border.all(color: AppColors.border),
      borderRadius: BorderRadius.circular(20),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(
        vertical: AppSpacing.micro,
        horizontal: AppSpacing.sm,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: AppColors.inkMuted),
          const SizedBox(width: AppSpacing.xs),
          Text(
            title,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: AppColors.inkMuted,
            ),
          ),
        ],
      ),
    ),
  );
}
