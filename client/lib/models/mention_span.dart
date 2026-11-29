import 'package:flutter/foundation.dart';

/// One committed `@member` token inside the composer draft, bound to an
/// directory identity alongside the displayed BB number.
@immutable
class MentionSpan {
  const MentionSpan({
    required this.start,
    required this.end,
    required this.account,
    this.userId,
    required this.label,
  });

  final int start;
  final int end;
  final String account;
  final String? userId;
  final String label;

  MentionSpan shift(int delta) => MentionSpan(
    start: start + delta,
    end: end + delta,
    account: account,
    userId: userId,
    label: label,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MentionSpan &&
          start == other.start &&
          end == other.end &&
          account == other.account &&
          userId == other.userId &&
          label == other.label;

  @override
  int get hashCode => Object.hash(start, end, account, userId, label);
}
