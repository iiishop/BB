import 'package:flutter/material.dart';

import '../app.dart';
import 'widgets/auth_widgets.dart';

/// The auth form stays mounted as the brand panel moves beside it on desktop.
class AuthShell extends StatelessWidget {
  const AuthShell({
    super.key,
    required this.title,
    required this.subtitle,
    required this.card,
    this.footer,
  });

  final String title;
  final String subtitle;
  final Widget card;
  final Widget? footer;

  static const Key brandPanelKey = Key('auth-brand-panel');
  static const Key formColumnKey = Key('auth-form-column');
  static const String sessionHint = '8 位账号登录 · 凭据保存在本机，重启后自动验证';

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final bool wide = constraints.maxWidth >= 960;
            final double inset = wide ? AppSpacing.lg : AppSpacing.md;
            return Align(
              alignment: wide ? Alignment.center : Alignment.topCenter,
              child: SingleChildScrollView(
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: EdgeInsets.fromLTRB(
                  inset,
                  inset,
                  inset,
                  AppSpacing.xl,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: wide ? 1080 : 480),
                    child: Flex(
                      direction: wide ? Axis.horizontal : Axis.vertical,
                      children: <Widget>[
                        if (wide) ...<Widget>[
                          const Expanded(
                            child: _BrandPanel(key: brandPanelKey),
                          ),
                          const SizedBox(width: AppSpacing.xxl),
                        ],
                        SizedBox(
                          key: formColumnKey,
                          width: wide ? 440 : double.infinity,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              if (!wide) ...<Widget>[
                                const BrandHeader(),
                                const SizedBox(height: AppSpacing.lg),
                              ],
                              Semantics(
                                header: true,
                                child: Text(title, style: text.headlineLarge),
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              Text(subtitle, style: text.bodyMedium),
                              const SizedBox(height: AppSpacing.lg),
                              AuthCard(padding: inset, child: card),
                              if (footer != null) ...<Widget>[
                                const SizedBox(height: AppSpacing.md),
                                footer!,
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}

class _BrandPanel extends StatelessWidget {
  const _BrandPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Container(
      constraints: const BoxConstraints(minHeight: 560),
      padding: const EdgeInsets.all(AppSpacing.xl),
      decoration: BoxDecoration(
        color: AppColors.accentDeep,
        borderRadius: BorderRadius.circular(AppRadius.panel),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const BrandHeader(onDark: true),
          const SizedBox(height: AppSpacing.xxl),
          Text(
            '只与你信任的人\n保持联系。',
            style: text.headlineMedium?.copyWith(color: AppColors.onAccent),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            '一个安静的私人社交空间。\n账号与身份由你自己掌握。',
            style: text.bodyMedium?.copyWith(color: AppColors.onAccent),
          ),
          const SizedBox(height: AppSpacing.xl),
          Row(
            children: <Widget>[
              const Icon(
                Icons.lock_outline_rounded,
                size: 16,
                color: AppColors.onAccent,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  AuthShell.sessionHint,
                  style: text.bodySmall?.copyWith(color: AppColors.onAccent),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
