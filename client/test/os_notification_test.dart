import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bb_client/models/auth_models.dart';
import 'package:bb_client/models/conversation_models.dart';
import 'package:bb_client/models/os_notification.dart';
import 'package:bb_client/services/auth_session.dart';
import 'package:bb_client/services/notification_checkpoint.dart';
import 'package:bb_client/services/notification_event_bus.dart';
import 'package:bb_client/services/notification_replay.dart';
import 'package:bb_client/services/notification_sources.dart';
import 'package:flutter_test/flutter_test.dart';

const _account = '10000001';
final _server = Uri.parse('https://fixture.invalid');
final _time = DateTime.utc(2030, 1, 1);
final _group = ConversationRef.group('group:${'a' * 32}');
final _direct = ConversationRef.direct(_account, '10000002');

NotificationFact _fact(
  int id,
  String type,
  Map<String, dynamic> fields, {
  DateTime? when,
}) {
  final occurred = when ?? _time;
  return (
    account: _account,
    eventId: id,
    type: type,
    occurredAt: occurred,
    data: {
      'type': type,
      'event_id': id,
      'occurred_at': occurred.toIso8601String(),
      ...fields,
    },
  );
}

NotificationFact _message(
  int id, {
  String? mention,
  bool group = true,
  DateTime? when,
}) => _fact(id, 'message.available', {
  'message_id': 'message-$id',
  'direction': 'incoming',
  'position': id,
  if (group) ...{'conversation': _group.toJson(), 'membership_revision': 1},
  if (!group) 'peer_account': '10000002',
  'mention': ?mention,
  'preview': '用户内容 $id',
}, when: when);

class _Sink implements PlatformNotificationSink {
  final controller = StreamController<String>.broadcast();
  final shown = <PresentedNotification>[];
  final cancelled = <String>[];
  @override
  Stream<String> get activations => controller.stream;
  @override
  Future<void> show(PresentedNotification notification) async =>
      shown.add(notification);
  @override
  Future<void> cancel(String id) async => cancelled.add(id);
}

class _Fixture {
  _Fixture({
    Future<void> Function(String, NotificationTarget)? remember,
    Future<void> Function(String)? forget,
  }) {
    bus = NotificationEventBus(
      sink: sink,
      adapters: notificationSources,
      settings: () => settings,
      watching: (ref) => ref == watching,
      muted: (ref) => muted.contains(ref),
      activationAllowed: (event) => allowed(event),
      activate: opened.add,
      clock: () => _time,
      remember: remember,
      forget: forget,
      pendingInitialActivation: () => pendingInitialId,
    );
  }
  final sink = _Sink();
  final muted = <ConversationRef>{};
  final opened = <NotifyEvent>[];
  Future<bool> Function(NotifyEvent) allowed = (_) async => true;
  ConversationRef? watching;
  String? pendingInitialId;
  NotificationSettings settings = const NotificationSettings();
  late final NotificationEventBus bus;
  Future<void> login(String generation, [String user = 'stable-a']) =>
      bus.setIdentity((homeServer: _server, stableUserId: user), generation);
  Future<void> dispose() async {
    await bus.dispose();
    await sink.controller.close();
  }
}

void main() {
  test('mute permits only recipient self mention after global, category and viewport checks', () async {
    final f = _Fixture();
    addTearDown(f.dispose);
    await f.login('a');
    f.muted.add(_group);
    await f.bus.dispatch([_message(1), _message(2, mention: 'all')], 'a');
    expect(f.sink.shown, isEmpty);
    f.watching = _group;
    await f.bus.dispatch([_message(3, mention: 'self')], 'a');
    f.watching = null;
    f.settings = const NotificationSettings(enabled: false);
    await f.bus.dispatch([_message(4, mention: 'self')], 'a');
    f.settings = const NotificationSettings(disabled: {NotifyCategory.group});
    await f.bus.dispatch([_message(5, mention: 'self')], 'a');
    expect(f.sink.shown, isEmpty);
    f.settings = const NotificationSettings(hideDetails: true);
    await f.bus.dispatch([_message(6, mention: 'self')], 'a');
    expect(f.sink.shown.single.body, '收到一条群消息');
  });

  for (final scenario
      in <({String name, void Function(_Fixture) change, String? body})>[
        (
          name: 'viewing the same conversation',
          change: (f) => f.watching = _group,
          body: null,
        ),
        (
          name: 'turning notifications off',
          change: (f) =>
              f.settings = const NotificationSettings(enabled: false),
          body: null,
        ),
        (
          name: 'disabling the category',
          change: (f) => f.settings = const NotificationSettings(
            disabled: {NotifyCategory.group},
          ),
          body: null,
        ),
        (
          name: 'muting the conversation',
          change: (f) => f.muted.add(_group),
          body: null,
        ),
        (
          name: 'viewing a different conversation',
          change: (f) => f.watching = _direct,
          body: '用户内容 1',
        ),
        (
          name: 'enabling notification privacy',
          change: (f) =>
              f.settings = const NotificationSettings(hideDetails: true),
          body: NotifyCategory.group.summary,
        ),
      ]) {
    test(
      'dispatch rechecks policy after ${scenario.name} during write',
      () async {
        final writing = Completer<void>();
        final resume = Completer<void>();
        final saved = <String, NotificationTarget>{};
        final f = _Fixture(
          remember: (id, target) async {
            saved[id] = target;
            if (!writing.isCompleted) {
              writing.complete();
              await resume.future;
            }
          },
          forget: (id) async => saved.remove(id),
        );
        addTearDown(f.dispose);
        await f.login('a');
        final delivery = f.bus.dispatch([_message(1)], 'a');
        await writing.future;
        scenario.change(f);
        final refreshed = f.bus.refreshPolicy();
        resume.complete();
        await delivery;
        await refreshed;
        if (scenario.body case final body?) {
          final notice = f.sink.shown.single;
          expect(notice.body, body);
          expect(saved[notice.id]?.event.conversation, _group);
          expect(
            saved[notice.id]?.mayShowDetails,
            body != NotifyCategory.group.summary,
          );
        } else {
          expect(f.sink.shown, isEmpty);
          expect(saved, isEmpty);
        }
        expect(f.sink.cancelled, isEmpty);
      },
    );
  }

  test(
    'blocked update clears the reused handle and its saved target',
    () async {
      final writing = Completer<void>();
      final resume = Completer<void>();
      final saved = <String, NotificationTarget>{};
      final f = _Fixture(
        remember: (id, target) async {
          saved[id] = target;
          if (target.event.entityId == '${_group.id}/message-2') {
            writing.complete();
            await resume.future;
          }
        },
        forget: (id) async => saved.remove(id),
      );
      addTearDown(f.dispose);
      await f.login('a');
      await f.bus.dispatch([_message(1)], 'a');
      final original = f.sink.shown.single.id;
      final update = f.bus.dispatch([_message(2)], 'a');
      await writing.future;
      final targetsDuringUpdate = saved.keys.toList();
      f.watching = _group;
      resume.complete();
      await update;
      expect(targetsDuringUpdate, [original]);
      expect(f.sink.shown, hasLength(1));
      expect(f.sink.cancelled, [original]);
      expect(saved, isEmpty);

      f.watching = null;
      await f.bus.dispatch([_message(3)], 'a');
      expect(f.sink.shown.last.body, '用户内容 3');
      expect(f.sink.shown.last.id, isNot(original));
    },
  );

  test('dedup, per-conversation batching, stale arrivals and old recall cancellation', () async {
    final f = _Fixture();
    addTearDown(f.dispose);
    await f.login('a');
    final old = _time.subtract(const Duration(hours: 1));
    await f.bus.dispatch([
      _message(1, when: old),
      _message(2),
      _message(3),
    ], 'a');
    expect(f.sink.shown.single.body, '用户内容 3');
    await f.bus.dispatch([_message(3)], 'a');
    final id = f.sink.shown.single.id;
    await f.bus.dispatch([
      _fact(4, 'message.recalled', {
        'conversation': _group.toJson(),
        'message_id': 'message-3',
      }, when: old),
      _message(3),
    ], 'a');
    expect(f.sink.cancelled, [id]);
    expect(f.sink.shown, hasLength(1));
    await f.login('b', 'stable-b');
    await f.bus.dispatch([_message(5)], 'a');
    expect(f.sink.shown, hasLength(1));
    await f.bus.dispatch([_message(3)], 'b');
    expect(f.sink.shown, hasLength(2));
  });

  test(
    'consecutive replay pages quietly update a single conversation handle',
    () async {
      final f = _Fixture();
      addTearDown(f.dispose);
      await f.login('a');
      await f.bus.dispatch([_message(1)], 'a');
      await f.bus.dispatch([_message(2)], 'a');
      expect(f.sink.shown, hasLength(2));
      expect(f.sink.shown.first.silent, isFalse);
      expect(f.sink.shown.last.silent, isTrue);
      expect(f.sink.shown.last.id, f.sink.shown.first.id);
      await f.bus.dispatch([
        _fact(3, 'message.recalled', {
          'conversation': _group.toJson(),
          'message_id': 'message-1',
        }),
      ], 'a');
      expect(f.sink.cancelled, isEmpty);
      await f.bus.dispatch([
        _fact(4, 'message.recalled', {
          'conversation': _group.toJson(),
          'message_id': 'message-2',
        }),
      ], 'a');
      expect(f.sink.cancelled, [f.sink.shown.last.id]);
    },
  );

  test(
    'group access revocation and policy changes retract outstanding notices',
    () async {
      final f = _Fixture();
      addTearDown(f.dispose);
      await f.login('a');
      await f.bus.dispatch([_message(2), _message(3, group: false)], 'a');
      await f.bus.dispatch([
        _fact(4, 'conversation.access_changed', {
          'conversation': _group.toJson(),
          'membership_revision': 1,
          'history_through': 3,
          'active': false,
        }),
        _message(2),
      ], 'a');
      expect(f.sink.cancelled, [f.sink.shown.first.id]);
      f.settings = const NotificationSettings(hideDetails: true);
      await f.bus.refreshPolicy();
      expect(f.sink.cancelled, f.sink.shown.map((item) => item.id));
    },
  );

  test(
    'registered call source honors private mute and terminal versions',
    () async {
      final f = _Fixture();
      addTearDown(f.dispose);
      f.bus.register((fact) {
        if (fact.type != 'fixture.call') return null;
        return NotifyEvent(
          category: NotifyCategory.call,
          entityId: 'call-1',
          revision: fact.eventId,
          conversation: _direct,
          occurredAt: fact.occurredAt,
          expiresAt: _time.add(const Duration(seconds: 20)),
          cancel: fact.data['terminal'] == true,
        );
      });
      await f.login('a');
      f.muted.add(_direct);
      await f.bus.dispatch([_fact(1, 'fixture.call', {})], 'a');
      expect(f.sink.shown, isEmpty);
      f.muted.clear();
      await f.bus.dispatch([_fact(2, 'fixture.call', {})], 'a');
      expect(f.sink.shown.single.urgent, isTrue);
      await f.bus.dispatch([
        _fact(4, 'fixture.call', {'terminal': true}),
        _fact(3, 'fixture.call', {}),
      ], 'a');
      expect(f.sink.cancelled, [f.sink.shown.single.id]);
    },
  );

  test(
    'redacted incoming call survives an unrelated mute until terminal state',
    () async {
      final instance = 'b' * 64;
      final caller = 'c' * 32;
      final callee = 'd' * 32;
      final id = 'e' * 32;
      NotificationFact call(int version, {required bool ringing}) => _fact(
        version + 30,
        ringing ? 'call.incoming' : 'call.changed',
        {
          'conversation': _direct.toJson(),
          'peer_account': '10000002',
          'call': {
            'call_id': id,
            'caller': {'instance_id': instance, 'user_id': caller},
            'callee': {'instance_id': instance, 'user_id': callee},
            'peer_user_id': caller,
            'peer_origin': {'instance_id': instance},
            'state': ringing ? 'ringing' : 'ended',
            'state_version': version,
            'ice_generation': 0,
            'accepted_here': false,
            'selected': false,
            'expires_at':
                _time.add(const Duration(seconds: 30)).millisecondsSinceEpoch /
                1000,
          },
        },
      );
      final f = _Fixture();
      addTearDown(f.dispose);
      f.settings = const NotificationSettings(hideDetails: true);
      await f.login('a');
      await f.bus.dispatch([call(1, ringing: true)], 'a');
      expect(f.sink.shown.single.urgent, isTrue);
      expect(f.sink.shown.single.body, NotifyCategory.call.summary);
      f.muted.add(_group);
      await f.bus.refreshPolicy();
      expect(f.sink.cancelled, isEmpty);
      await f.bus.dispatch([
        call(2, ringing: false),
        call(1, ringing: true),
      ], 'a');
      expect(f.sink.cancelled, [f.sink.shown.single.id]);
      expect(f.sink.shown, hasLength(1));
    },
  );

  test(
    'projected Space and enrollment events update or revoke the same OS handle',
    () async {
      final f = _Fixture();
      addTearDown(f.dispose);
      await f.login('a');
      NotificationFact space(int id, String action) =>
          _fact(id, 'space.interaction_notice', {
            'notice_id': 'notice-1',
            'interaction_kind': 'like',
            'revision': id,
            'action': action,
            'post_ref': action == 'cancel'
                ? null
                : {'instance_id': 'a' * 64, 'post_id': 'post-1'},
            'comment_ref': null,
            'actor_ref': null,
          });
      await f.bus.dispatch([
        _fact(1, 'space.changed', {'notification_id': 'notice-1'}),
        space(2, 'show'),
        _fact(3, 'group.enrollment_notice', {
          'notice_id': 'n-2',
          'request_id': 'r-1',
          'revision': 3,
          'kind': 'group_application',
          'state': 'pending',
          'action': 'show',
          'target': _group.toJson(),
        }),
      ], 'a');
      expect(f.sink.shown, hasLength(2));
      await f.bus.dispatch([space(4, 'update')], 'a');
      expect(f.sink.shown.last.id, f.sink.shown.first.id);
      await f.bus.dispatch([space(5, 'cancel')], 'a');
      expect(f.sink.cancelled, [f.sink.shown.first.id]);
    },
  );

  test('later click supersedes a slow initial permission check', () async {
    final f = _Fixture();
    addTearDown(f.dispose);
    await f.login('a');
    await f.bus.dispatch([_message(1), _message(2, group: false)], 'a');
    final gate = Completer<bool>();
    f.allowed = (event) =>
        event.conversation == _group ? gate.future : Future.value(true);
    final first = f.bus.openInitial(f.sink.shown.first.id);
    await f.bus.open(f.sink.shown.last.id);
    gate.complete(true);
    await first;
    expect(f.opened.map((e) => e.conversation), [_direct]);
  });

  test(
    'in-flight permission recheck cannot open old login after account rotation',
    () async {
      final f = _Fixture();
      addTearDown(f.dispose);
      await f.login('a');
      await f.bus.dispatch([_message(1)], 'a');
      final gate = Completer<bool>();
      f.allowed = (_) => gate.future;
      final click = f.bus.open(f.sink.shown.single.id);
      await f.login('b');
      gate.complete(true);
      await click;
      expect(f.opened, isEmpty);
      expect(f.sink.cancelled, [f.sink.shown.single.id]);
    },
  );

  test('cold start only recovers the restored credential and cancellation removes its target', () async {
    final directory = await Directory.systemTemp.createTemp(
      'bb-notice-checkpoint-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final session = AuthSession();
    const user = AuthUser(account: _account, username: 'fixture');
    session.establish(token: 'restored-test-credential', user: user);
    final checkpoint = NotificationCheckpoint(
      directory,
      _server,
      session.identity!,
    );
    final event = notificationSources.first(_message(1, group: false))!;
    await checkpoint.remember('opaque', (event: event, mayShowDetails: false));
    await checkpoint.advance(19);
    session.establish(token: 'different-test-credential', user: user);
    final different = NotificationCheckpoint(
      directory,
      _server,
      session.identity!,
    );
    expect(await different.load(), isNull);
    expect(different.lookup('opaque'), isNull);
    session.establish(token: 'restored-test-credential', user: user);
    final restored = NotificationCheckpoint(
      directory,
      _server,
      session.identity!,
    );
    expect(await restored.load(), 19);
    expect(restored.lookup('opaque')!.conversation, _direct);
    expect(restored.lookup('opaque')!.detail, isNull);
    await restored.forget('opaque');
    final reloaded = NotificationCheckpoint(
      directory,
      _server,
      session.identity!,
    );
    expect(await reloaded.load(), 19);
    expect(reloaded.lookup('opaque'), isNull);
  });

  for (final hide in [false, true]) {
    test(
      'cold activation opens the direct conversation (hideDetails=$hide)',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'bb-cold-notice-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final session = AuthSession()
          ..establish(
            token: 'cold-test-credential',
            user: const AuthUser(account: _account, username: 'fixture'),
          );
        final settings = NotificationSettings(hideDetails: hide);
        final checkpoint = NotificationCheckpoint(
          directory,
          _server,
          session.identity!,
        );
        final before = _Fixture(remember: checkpoint.remember)
          ..settings = settings;
        addTearDown(before.dispose);
        await before.login('before');
        await before.bus.dispatch([_message(1, group: false)], 'before');
        final shown = before.sink.shown.single;
        expect(shown.body, hide ? NotifyCategory.direct.summary : '用户内容 1');

        final restored = NotificationCheckpoint(
          directory,
          _server,
          session.identity!,
        );
        await restored.load();
        expect(restored.lookup(shown.id)?.conversation, _direct);
        expect(restored.targets[shown.id]?.mayShowDetails, !hide);
        final after = _Fixture(forget: restored.forget)
          ..settings = settings
          ..pendingInitialId = shown.id;
        addTearDown(after.dispose);
        await after.login('after');
        await after.bus.restore(restored.targets, 'after');
        await after.bus.refreshPolicy();
        expect(after.sink.cancelled, isEmpty);
        after.pendingInitialId = null;
        await after.bus.openInitial(shown.id);
        expect(after.opened.map((event) => event.conversation), [_direct]);
      },
    );
  }

  for (final allowed in [false, true]) {
    test(
      'withdrawn legacy initial click checks current access (allowed=$allowed)',
      () async {
        final directory = await Directory.systemTemp.createTemp(
          'bb-legacy-notice-',
        );
        addTearDown(() => directory.delete(recursive: true));
        final session = AuthSession()
          ..establish(
            token: 'legacy-test-credential',
            user: const AuthUser(account: _account, username: 'fixture'),
          );
        final checkpoint = NotificationCheckpoint(
          directory,
          _server,
          session.identity!,
        );
        final event = notificationSources.first(_message(1, group: false))!;
        await checkpoint.remember('legacy', (
          event: event,
          mayShowDetails: false,
        ));
        final file = directory.listSync().whereType<File>().single;
        final saved =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        (saved['targets']['legacy'] as Map<String, dynamic>).remove(
          'may_show_details',
        );
        await file.writeAsString(jsonEncode(saved));

        final restored = NotificationCheckpoint(
          directory,
          _server,
          session.identity!,
        );
        await restored.load();
        expect(restored.targets['legacy']?.mayShowDetails, isTrue);
        final checked = <ConversationRef?>[];
        final f = _Fixture(forget: restored.forget)
          ..pendingInitialId = 'legacy'
          ..settings = const NotificationSettings(hideDetails: true)
          ..allowed = (event) async {
            checked.add(event.conversation);
            return allowed;
          };
        addTearDown(f.dispose);
        await f.login('a');
        await f.bus.restore(restored.targets, 'a');
        await f.bus.refreshPolicy();
        expect(f.sink.cancelled, ['legacy']);
        expect(restored.lookup('legacy')?.conversation, _direct);
        await f.bus.open('legacy');
        expect(checked, isEmpty);
        f.pendingInitialId = null;
        await f.bus.openInitial('legacy');
        expect(checked, [_direct]);
        expect(restored.lookup('legacy'), isNull);
        expect(f.opened.map((event) => event.conversation), [
          if (allowed) _direct,
        ]);
        await f.bus.openInitial('legacy');
        expect(checked, [_direct]);
      },
    );
  }

  test('a withdrawn initial click cannot cross an account rotation', () async {
    final requested = Completer<void>();
    final response = Completer<bool>();
    final f = _Fixture()
      ..pendingInitialId = 'legacy'
      ..settings = const NotificationSettings(hideDetails: true)
      ..allowed = (_) {
        requested.complete();
        return response.future;
      };
    addTearDown(f.dispose);
    await f.login('a');
    final event = notificationSources.first(_message(1, group: false))!;
    await f.bus.restore({'legacy': (event: event, mayShowDetails: true)}, 'a');
    await f.bus.refreshPolicy();
    expect(f.sink.cancelled, ['legacy']);
    f.pendingInitialId = null;
    final opening = f.bus.openInitial('legacy');
    await requested.future;
    await f.login('b', 'stable-b');
    response.complete(true);
    await opening;
    expect(f.opened, isEmpty);
  });

  test(
    'HTTP snapshot sets start and late replay after stop cannot commit',
    () async {
      final session = AuthSession()
        ..establish(
          token: 'fixture',
          user: const AuthUser(account: _account, username: 'fixture'),
        );
      final provider = _Provider();
      final commits = <NotificationFact>[];
      final checkpoints = <int>[];
      final worker = NotificationReplay(
        provider: provider,
        owner: session.identity!,
        commit: (batch) async => commits.addAll(batch),
        saveCursor: (cursor) async => checkpoints.add(cursor),
        onUnauthorized: () => fail('unexpected 401'),
      );
      addTearDown(provider.signals.close);
      addTearDown(worker.stop);
      worker.start();
      expect(await provider.firstAfter.future, 41);
      provider.signals.add(null);
      await Future<void>.delayed(Duration.zero);
      expect(provider.requests, 1);
      worker.stop();
      provider.firstPage.complete((
        next: 42,
        more: false,
        facts: [_message(42)],
      ));
      await Future<void>.delayed(Duration.zero);
      expect(commits, isEmpty);
      expect(checkpoints, isEmpty);
    },
  );
}

class _Provider implements PushProvider {
  final firstAfter = Completer<int>();
  final firstPage = Completer<NotificationReplayPage>();
  final signals = StreamController<void>();
  int requests = 0;
  @override
  Future<int> head(AuthIdentity owner) async => 41;
  @override
  Future<Stream<void>> hints(AuthIdentity owner) async => signals.stream;
  @override
  Future<NotificationReplayPage> replay(AuthIdentity owner, int after) {
    requests += 1;
    if (!firstAfter.isCompleted) firstAfter.complete(after);
    return firstPage.future;
  }
}
