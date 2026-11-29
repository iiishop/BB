/// Viewer-relative permission returned by the chat application API.
class SendCapability {
  const SendCapability({required this.canSend, this.reason, this.message});

  final bool canSend;
  final String? reason;
  final String? message;

  static SendCapability? parseOptional(Object? json) {
    if (json == null) return null;
    if (json is! Map<String, dynamic> || json['can_send'] is! bool) {
      throw const FormatException('invalid send capability');
    }
    final bool canSend = json['can_send'] as bool;
    final Object? reason = json['reason'];
    final Object? message = json['message'];
    if (canSend
        ? reason != null || message != null
        : reason is! String ||
              reason.isEmpty ||
              message is! String ||
              message.isEmpty) {
      throw const FormatException('invalid send capability reason or message');
    }
    return SendCapability(
      canSend: canSend,
      reason: reason as String?,
      message: message as String?,
    );
  }
}
