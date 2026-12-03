import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app.dart';
import '../../validation/auth_rules.dart';
import 'app_primary_button.dart';
import 'app_status.dart';

/// The small square BB monogram used by both layouts.
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.onDark = false, this.size = 44});

  final bool onDark;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: onDark ? AppColors.surface : AppColors.accent,
        borderRadius: BorderRadius.circular(AppRadius.brand),
      ),
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xs),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            'BB',
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
              color: onDark ? AppColors.accentDeep : AppColors.onAccent,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}

/// Wordmark row shared by the compact header and desktop brand panel.
class BrandHeader extends StatelessWidget {
  const BrandHeader({super.key, this.onDark = false});

  final bool onDark;

  @override
  Widget build(BuildContext context) {
    final TextTheme text = Theme.of(context).textTheme;
    return Row(
      children: <Widget>[
        BrandMark(onDark: onDark, size: AppSpacing.xxl),
        const SizedBox(width: AppSpacing.smPlus),
        Expanded(
          child: Text(
            '私人社交',
            style: text.bodySmall?.copyWith(
              color: onDark ? AppColors.onAccent : AppColors.inkMuted,
            ),
          ),
        ),
      ],
    );
  }
}

/// White content card shared by every auth step.
class AuthCard extends StatelessWidget {
  const AuthCard({super.key, required this.padding, required this.child});

  final double padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.all(padding),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.border),
      ),
      child: child,
    );
  }
}

/// Readable, announced failure message shown above the form fields.
class AuthErrorBanner extends StatelessWidget {
  const AuthErrorBanner({super.key, required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => AppStatusBanner.error(message: message);
}

/// Informational / warning notice with an optional retry action.
///
/// Used for persisted-session restore outcomes: an expired credential (error)
/// or an unreachable server (warning, credential kept, never shown as logged in).
class AuthNotice extends StatelessWidget {
  const AuthNotice({
    super.key,
    required this.message,
    this.isError = false,
    this.onRetry,
    this.retryLabel = '重试验证',
  });

  final String message;
  final bool isError;
  final VoidCallback? onRetry;
  final String retryLabel;

  @override
  Widget build(BuildContext context) {
    final Widget? action = onRetry == null
        ? null
        : TextButton(onPressed: onRetry, child: Text(retryLabel));
    return isError
        ? AppStatusBanner.error(message: message, action: action)
        : AppStatusBanner.offline(message: message, action: action);
  }
}

/// Full-width primary action with a busy state that keeps its height stable.
class AuthPrimaryButton extends StatelessWidget {
  const AuthPrimaryButton({
    super.key,
    required this.label,
    this.busy = false,
    required this.onPressed,
  });

  final String label;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return AppPrimaryButton(
      label: label,
      busy: busy,
      minHeight: 56,
      onPressed: onPressed,
    );
  }
}

/// Text field with a visible label, optional obscure toggle and inline error.
class AuthTextField extends StatelessWidget {
  const AuthTextField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
    this.validator,
    this.focusNode,
    this.nextFocusNode,
    this.obscure = false,
    this.onToggleObscure,
    this.keyboardType,
    this.textInputAction,
    this.autofillHints,
    this.inputFormatters,
    this.maxLength,
    this.onChanged,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final String? Function(String?)? validator;
  final FocusNode? focusNode;
  final FocusNode? nextFocusNode;
  final bool obscure;
  final VoidCallback? onToggleObscure;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final Iterable<String>? autofillHints;
  final List<TextInputFormatter>? inputFormatters;
  final int? maxLength;
  final ValueChanged<String>? onChanged;

  /// Invoked when the keyboard's done/enter action is used on the last field.
  final VoidCallback? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: controller,
      focusNode: focusNode,
      validator: validator,
      obscureText: obscure,
      keyboardType: keyboardType,
      textInputAction: textInputAction,
      autofillHints: autofillHints,
      inputFormatters: inputFormatters,
      maxLength: maxLength,
      onChanged: onChanged,
      onFieldSubmitted: nextFocusNode != null
          ? (String _) => nextFocusNode!.requestFocus()
          : (String _) => onSubmitted?.call(),
      style: Theme.of(context).textTheme.bodyMedium,
      decoration: InputDecoration(
        labelText: label,
        floatingLabelBehavior: FloatingLabelBehavior.always,
        hintText: hint,
        counterText: '',
        suffixIcon: onToggleObscure == null
            ? null
            : IconButton(
                onPressed: onToggleObscure,
                tooltip: obscure ? '显示密码' : '隐藏密码',
                icon: Icon(
                  obscure
                      ? Icons.visibility_rounded
                      : Icons.visibility_off_rounded,
                  size: 20,
                ),
              ),
      ),
    );
  }
}

/// Live password rule checklist; text carries the meaning, the icon reinforces.
class PasswordRules extends StatelessWidget {
  const PasswordRules({super.key, required this.password});

  final String password;

  static const List<(String, String)> _rules = <(String, String)>[
    ('min_length', AuthRules.passwordMinLengthMessage),
    ('missing_uppercase', AuthRules.passwordUppercaseMessage),
    ('missing_lowercase', AuthRules.passwordLowercaseMessage),
    ('missing_digit', AuthRules.passwordDigitMessage),
  ];

  @override
  Widget build(BuildContext context) {
    final Set<String> missing = AuthRules.passwordIssueCodes(password);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        for (final (String code, String message) in _rules)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Row(
              children: <Widget>[
                Icon(
                  missing.contains(code)
                      ? Icons.radio_button_unchecked_rounded
                      : Icons.check_circle_rounded,
                  size: 16,
                  color: missing.contains(code)
                      ? AppColors.inkMuted
                      : AppColors.success,
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(
                    message,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: missing.contains(code)
                          ? AppColors.inkMuted
                          : AppColors.success,
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}
