import 'dart:convert';

import 'package:bb_client/models/chat_models.dart';
import 'package:bb_client/services/markdown_media.dart';
import 'package:bb_client/services/outgoing_part.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const timeout = Duration(seconds: 5);
  test('only actual Markdown image nodes become ordered snapshots', () async {
    const image = '![**x** [y]](https://example.org/foo(bar).png "title")';
    const reference = '![ref][id]';
    const literal = r'\![escaped](https://example.org/nope)';
    const code = '`![code](https://example.org/nope)`';
    const text =
        '😀 $literal $code\r\n\r\n$image $reference\r\n\r\n'
        '[id]: https://example.org/ref.png';
    final parts = await expandMarkdownMedia([
      const OutgoingText(text),
      const OutgoingMention('10000002'),
    ], diagramTimeout: timeout);
    final snapshots = parts.whereType<OutgoingImage>();
    expect(snapshots.map((part) => part.markdownSource), [image, reference]);
    expect(
      snapshots.first.timeoutFallback,
      r'[x \[y\]](https://example.org/foo\(bar\).png)',
    );
    expect(parts.last, isA<OutgoingMention>());
    expect(
      parts.whereType<OutgoingText>().map((part) => part.text).join(),
      text.replaceFirst(image, '').replaceFirst(reference, ''),
    );
  });

  test(
    'Mermaid generates a PNG and leaves invalid fenced source in place',
    () async {
      const valid = '```mermaid\ngraph TD\nA[Start] --> B[Finish]\n```';
      const invalid = '```mermaid\n!! invalid syntax\n```';
      const text = '$invalid\n\n$valid\n\nDone';
      final parts = await expandMarkdownMedia([
        const OutgoingText(text),
      ], diagramTimeout: timeout);
      final diagram = parts.whereType<OutgoingImage>().single;
      expect(diagram.markdownSource, valid);
      expect(diagram.timeoutFallback, valid);
      expect(diagram.source.bytes!.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      expect(
        parts.whereType<OutgoingText>().map((part) => part.text).join(),
        text.replaceFirst(valid, ''),
      );
    },
  );

  test('committed history preserves structured mentions, order and source', () {
    final wire = {
      'id': 'message-1',
      'position': 1,
      'created_at': '2026-11-28T00:00:00Z',
      'kind': 'body',
      'sender_account': '10000001',
      'sender_username': 'Alice',
      'conversation': {
        'type': 'group',
        'id': 'group:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      },
      'body_format': 'markdown',
      'content': [
        {'type': 'text', 'text': '**'},
        {'type': 'mention', 'account': '10000002', 'text': '@旧昵称'},
        {
          'type': 'image',
          'media_id': 'media-1',
          'markdown_source': '![label](https://example.org/x.png)',
        },
        {'type': 'text', 'text': '**'},
      ],
      'attachment': null,
    };
    final message = ChatMessage.fromJson(wire).withOperationId('op-1');
    final reopened = ChatMessage.fromJson(
      jsonDecode(jsonEncode(messageToJson(message, includeAssociation: true))),
    );
    expect(reopened.bodyFormat, 'markdown');
    expect(
      reopened.parts[1],
      isA<MentionPart>()
          .having((part) => part.account, 'account', '10000002')
          .having((part) => part.text, 'send-time display text', '@旧昵称'),
    );
    expect(messageToJson(reopened)['content'], wire['content']);
  });
}
