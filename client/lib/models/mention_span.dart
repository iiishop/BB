import 'package:flutter/foundation.dart';

/// One committed `@member` token inside the composer draft, bound to an
/// immutable 8-digit BB account rather than plain text matching.
@immutable
class MentionSpan {
  const MentionSpan({
    required this.start,
    required this.end,
    required this.account,
    required this.label,
  });

  final int start;
  final int end;
  final String account;
  final String label;

  MentionSpan shift(int delta) => MentionSpan(
    start: start + delta,
    end: end + delta,
    account: account,
    label: label,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MentionSpan &&
          start == other.start &&
          end == other.end &&
          account == other.account &&
          label == other.label;

  @override
  int get hashCode => Object.hash(start, end, account, label);
}
