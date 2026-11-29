import '../models/chat_models.dart';
import 'media_source.dart';

/// One ordered body draft segment supplied by the UI or the local API.
sealed class OutgoingPart {
  const OutgoingPart();

  BodySendPart toWirePart(String? mediaId);
}

class OutgoingText extends OutgoingPart {
  const OutgoingText(this.text, {this.mentions = const <MessageMention>[]});

  final String text;
  final List<MessageMention> mentions;

  @override
  BodySendPart toWirePart(String? mediaId) =>
      mentions.isEmpty ? TextPart(text) : MentionedTextSendPart(text, mentions);
}

class OutgoingMention extends OutgoingPart {
  const OutgoingMention(this.account, {this.displayText, this.userId});

  final String account;
  final String? userId;
  final String? displayText;

  @override
  MentionSendPart toWirePart(String? mediaId) =>
      MentionSendPart(account, userId: userId);
}

class OutgoingImage extends OutgoingPart {
  const OutgoingImage(this.source, {this.markdownSource, this.timeoutFallback});

  final MediaSource source;
  final String? markdownSource;
  final String? timeoutFallback;

  @override
  MessagePart toWirePart(String? mediaId) {
    if (mediaId == null || mediaId.isEmpty) {
      throw StateError('image part has no resolved media id');
    }
    return ImagePart(mediaId, markdownSource: markdownSource);
  }
}
