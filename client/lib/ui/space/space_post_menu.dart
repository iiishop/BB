import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/space_models.dart';
import '../widgets/anchored_focus_menu.dart';
import 'space_visibility.dart';

enum _PostPanel { visibility, delete }

class SpacePostMenu extends StatelessWidget {
  const SpacePostMenu({
    super.key,
    required this.post,
    required this.buildCard,
    required this.onOpen,
    required this.onRepost,
    this.onVisibilityChanged,
    this.onDelete,
  });

  final SpacePost post;
  final Widget Function(BuildContext, Widget?) buildCard;
  final VoidCallback? onOpen;
  final VoidCallback? onRepost;
  final ValueChanged<String>? onVisibilityChanged;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    if (onOpen == null && onVisibilityChanged == null && onDelete == null) {
      return buildCard(context, null);
    }
    return AnchoredFocusMenu<_PostPanel>(
      label: '动态操作',
      focusRadius: BorderRadius.circular(AppRadius.card),
      dangerPanel: _PostPanel.delete,
      objectBuilder: (context, trigger, _) => buildCard(context, trigger),
      triggerBuilder: (context, focus, menu) => IconButton(
        key: ValueKey('space-post-more-${post.postId}'),
        focusNode: focus,
        tooltip: '更多',
        onPressed: menu.toggle,
        icon: const Icon(Icons.more_horiz_rounded, color: AppColors.inkMuted),
      ),
      panelBuilder: (context, panel, menu) => switch (panel) {
        null => _actions(menu),
        _PostPanel.visibility => _panel(
          title: '可见范围',
          onBack: menu.back,
          child: SpaceVisibilityOptions(
            value: post.visibility,
            onChanged: (value) {
              menu.dismiss();
              onVisibilityChanged?.call(value);
            },
          ),
        ),
        _PostPanel.delete => _panel(
          title: '删除说说',
          onBack: menu.back,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.smPlus,
              AppSpacing.xs,
              AppSpacing.smPlus,
              AppSpacing.smPlus,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (post.text.trim().isNotEmpty)
                  Text(
                    '「${post.text.trim()}」',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.labelMedium,
                  ),
                const Text('删除后无法恢复。正文、图片和全部评论互动都会失效，别人的转发仍会保留。'),
                const SizedBox(height: AppSpacing.sm),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          backgroundColor: AppColors.surface,
                          foregroundColor: AppColors.ink,
                          side: const BorderSide(color: AppColors.border),
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                          ),
                        ),
                        onPressed: menu.back,
                        child: const Text('取消', textAlign: TextAlign.center),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: FilledButton(
                        style: FilledButton.styleFrom(
                          backgroundColor: AppColors.danger,
                          foregroundColor: AppColors.surface,
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.xs,
                          ),
                        ),
                        onPressed: onDelete == null
                            ? null
                            : () {
                                menu.dismiss();
                                onDelete!.call();
                              },
                        child: const Text('确认删除', textAlign: TextAlign.center),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          danger: true,
        ),
      },
    );
  }

  Widget _actions(AnchoredFocusMenuController<_PostPanel> menu) => Padding(
    padding: const EdgeInsets.all(AppSpacing.xs),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (onVisibilityChanged != null)
          _action(
            icon: Icons.visibility_outlined,
            title: '切换可见范围',
            detail: spaceVisibilityLabel(post.visibility),
            onPressed: () => menu.showPanel(_PostPanel.visibility),
          ),
        if (onOpen != null)
          _action(
            icon: Icons.article_outlined,
            title: '查看详情',
            onPressed: () {
              menu.dismiss();
              onOpen!.call();
            },
          ),
        if (onRepost != null)
          _action(
            icon: Icons.repeat_rounded,
            title: '转发',
            onPressed: () {
              menu.dismiss();
              onRepost!.call();
            },
          ),
        if (onDelete != null) ...[
          const Divider(height: 1, color: AppColors.border),
          _action(
            icon: Icons.delete_outline_rounded,
            title: '删除说说',
            onPressed: () => menu.showPanel(_PostPanel.delete),
            danger: true,
          ),
        ],
      ],
    ),
  );

  Widget _action({
    required IconData icon,
    required String title,
    required VoidCallback onPressed,
    String? detail,
    bool danger = false,
  }) => TextButton(
    onPressed: onPressed,
    style: TextButton.styleFrom(
      alignment: AlignmentDirectional.centerStart,
      minimumSize: const Size(0, AppSpacing.xxl),
      visualDensity: VisualDensity.standard,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.compact),
      ),
      foregroundColor: danger ? AppColors.danger : AppColors.ink,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppSpacing.xs,
      ),
    ),
    child: Row(
      children: [
        Icon(icon, size: 18),
        const SizedBox(width: AppSpacing.sm),
        Expanded(flex: 5, child: Text(title)),
        if (detail != null) ...[
          const SizedBox(width: AppSpacing.xs),
          Flexible(
            flex: 2,
            child: Text(
              detail,
              textAlign: TextAlign.end,
              style: const TextStyle(color: AppColors.inkMuted),
            ),
          ),
          const Icon(
            Icons.chevron_right_rounded,
            size: 16,
            color: AppColors.inkMuted,
          ),
        ],
      ],
    ),
  );

  Widget _panel({
    required String title,
    required VoidCallback onBack,
    required Widget child,
    bool danger = false,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          IconButton(
            tooltip: '返回操作菜单',
            onPressed: onBack,
            icon: const Icon(Icons.chevron_left_rounded),
          ),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontWeight: FontWeight.w600,
                color: danger ? AppColors.danger : AppColors.ink,
              ),
            ),
          ),
        ],
      ),
      child,
    ],
  );
}
