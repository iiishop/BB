import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _sharedHelper = 'lib/ui/display_features.dart';

// Each excerpt grants one occurrence in its original file. Include the full
// scope of each unfiltered list or loop variable so later uses need review.
const _approvedExcerpts = <String, List<String>>{
  _sharedHelper: [
    'isFoldFeature(feature) && feature.state == DisplayFeatureState.postureFlat;',
  ],
  'lib/ui/home_view.dart': [
    '''displayFeatures: translateDisplayFeatures(
            media.displayFeatures,
            Offset(-padding.left, -padding.top),
          ),''',
  ],
  'lib/ui/home_navigation.dart': [
    '''displayFeatures: translateDisplayFeatures(
                media.displayFeatures,
                Offset(-offset, 0),
              ),''',
  ],
  'lib/ui/chat/chat_workspace.dart': [
    '''for (final DisplayFeature feature in MediaQuery.displayFeaturesOf(
      context,
    )) {
      if (isFoldFeature(feature) && isVerticalFeature(feature)) {
        return feature;
      }
    }''',
  ],
  'lib/ui/space/space_layout.dart': [
    '''for (final DisplayFeature feature in media.displayFeatures) {
      if (!isFoldFeature(feature) || (compactShell && _isFlatCrease(feature))) {
        continue;
      }
      final Rect bounds = feature.bounds;
      if (bounds.height > 1 && bounds.height > bounds.width) {
        vertical = feature;
      } else if (bounds.width > 1 && !_isFlatCrease(feature)) {
        horizontal = feature;
      }
    }''',
  ],
  'lib/ui/profile/profile_panel.dart': [
    '''ProfilePanelMode resolveProfilePanelMode(BuildContext context) {
  final List<DisplayFeature> features = MediaQuery.displayFeaturesOf(context);
  final bool folded = features.any(isFlatFoldFeature);
  if (folded) {
    return ProfilePanelMode.folded;
  }
  return MediaQuery.sizeOf(context).width < 600
      ? ProfilePanelMode.mobile
      : ProfilePanelMode.desktop;
}''',
    '''for (final DisplayFeature feature in MediaQuery.displayFeaturesOf(context)) {
    if (!isFlatFoldFeature(feature)) {
      continue;
    }
    final Rect bounds = feature.bounds;
    if (isVerticalFeature(feature) && bounds.left > 0) {
      return bounds.left.clamp(280.0, size.width - 1);
    }
  }''',
    '''final bool folded = MediaQuery.displayFeaturesOf(context)
        .any(isFlatFoldFeature);''',
  ],
  'lib/ui/notifications/notification_center.dart': [
    '''for (final DisplayFeature feature in media.displayFeatures) {
      if (isFlatFoldFeature(feature) &&
          isVerticalFeature(feature) &&
          feature.bounds.left > media.padding.left) {
        foldedWidth = (feature.bounds.left - media.padding.left).clamp(
          0,
          media.size.width,
        );
        break;
      }
    }''',
  ],
};

// Match source spellings, including Dart's inferred enum member syntax.
final _guardedReference = RegExp(
  r'\bdisplayFeatures(?:Of)?\b|\bposture(?:Flat|HalfOpened)\b'
  r'|(?:\bDisplayFeatureType\s*)?\.\s*cutout\b'
  r'|\bDisplayFeatureState\s*\.\s*unknown\b',
);

Iterable<String> _violations(String path, String source) sync* {
  source = source.replaceAll('\r\n', '\n');
  final approvedRanges = <({int start, int end})>[];
  for (final excerpt in _approvedExcerpts[path] ?? const <String>[]) {
    final start = source.indexOf(excerpt);
    if (start >= 0) {
      approvedRanges.add((start: start, end: start + excerpt.length));
    }
  }
  for (final match in _guardedReference.allMatches(source)) {
    if (approvedRanges.any(
      (range) => match.start >= range.start && match.end <= range.end,
    )) {
      continue;
    }
    final line =
        '\n'
            .allMatches(source, 0)
            .takeWhile((newline) => newline.start < match.start)
            .length +
        1;
    final reference = match[0]!.replaceAll(RegExp(r'\s+'), ' ');
    yield 'client/$path:$line: $reference';
  }
}

void main() {
  test('client source follows DESIGN.md A-07 MUST', () {
    final files = Directory('lib')
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .where((file) => file.path.endsWith('.dart'));
    expect(files, isNotEmpty, reason: 'Expected Dart sources under client/lib');
    final violations = [
      for (final file in files)
        ..._violations(
          file.path.replaceAll('\\', '/'),
          file.readAsStringSync(),
        ),
    ]..sort();

    expect(
      violations,
      isEmpty,
      reason:
          'Follow DESIGN.md §8.1 A-07 MUST. Reuse client/$_sharedHelper '
          '(isFoldFeature / isFlatFoldFeature) for folds and hinges. '
          'Handle cutouts with SafeArea or MediaQuery.padding.',
    );
  });

  test('flags raw feature reads, cutouts and fold posture checks', () {
    const path = 'lib/ui/new_page.dart';
    const examples = {
      'if (MediaQuery.of(context).displayFeatures.isNotEmpty) split();':
          'displayFeatures',
      'final readFeatures = MediaQuery.displayFeaturesOf;': 'displayFeaturesOf',
      'if (MediaQuery.displayFeaturesOf(context).isNotEmpty) split();':
          'displayFeaturesOf',
      'if (feature.type == ui.DisplayFeatureType.cutout) clip();':
          'DisplayFeatureType.cutout',
      'if (feature.type == .cutout) split();': '.cutout',
      'if (feature.state == DisplayFeatureState.postureFlat) split();':
          'postureFlat',
      'if (feature.state == .postureHalfOpened) clip();': 'postureHalfOpened',
      'if (feature.state == DisplayFeatureState.unknown) split();':
          'DisplayFeatureState.unknown',
    };
    for (final MapEntry(:key, :value) in examples.entries) {
      expect(_violations(path, '\n$key'), ['client/$path:2: $value']);
    }
    expect(
      _violations(path, 'if (isFlatFoldFeature(feature)) split();'),
      isEmpty,
    );
  });

  test('approval applies to one guarded excerpt in its original file', () {
    const path = 'lib/ui/profile/profile_panel.dart';
    const approved =
        '''final bool folded = MediaQuery.displayFeaturesOf(context)
        .any(isFlatFoldFeature);''';
    const violation = 'client/$path:3: displayFeaturesOf';
    expect(_violations(path, approved), isEmpty);
    expect(_violations(path, '$approved\n$approved'), [violation]);
    expect(
      _violations(path, '$approved\nMediaQuery.displayFeaturesOf(context);'),
      [violation],
    );
    expect(_violations('lib/new_page.dart', approved), [
      'client/lib/new_page.dart:1: displayFeaturesOf',
    ]);
  });

  test('rejects layout decisions that reuse unfiltered display features', () {
    const cases = [
      (
        path: 'lib/ui/profile/profile_panel.dart',
        before: 'if (folded) {',
        after: 'if (folded || features.isNotEmpty) {',
        reference: 'displayFeaturesOf',
      ),
      (
        path: 'lib/ui/profile/profile_panel.dart',
        before: 'return MediaQuery.sizeOf(context).width < 600',
        after:
            'return features.isEmpty && MediaQuery.sizeOf(context).width < 600',
        reference: 'displayFeaturesOf',
      ),
      (
        path: 'lib/ui/notifications/notification_center.dart',
        before: '        break;\n      }\n    }\n\n    return Scaffold(',
        after:
            '        break;\n      }\n'
            '      foldedWidth = feature.bounds.left;\n'
            '    }\n\n    return Scaffold(',
        reference: 'displayFeatures',
      ),
    ];
    for (final (:path, :before, :after, :reference) in cases) {
      final source = File(path).readAsStringSync().replaceAll('\r\n', '\n');
      final mutated = source.replaceFirst(before, after);
      expect(mutated, isNot(source), reason: 'Expected mutation in $path');
      expect(_violations(path, source), isEmpty);
      expect(_violations(path, mutated), [
        allOf(startsWith('client/$path:'), endsWith(': $reference')),
      ]);
    }
  });
}
