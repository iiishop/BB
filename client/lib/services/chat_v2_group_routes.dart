part of 'chat_v2.dart';

const _identityField = 'expected_identity';
const _conversationField = 'conversation';
const _announcementsPath = '/v2/groups/announcements';
const _recallPath = '/v2/chat/recall_message';
const _announcementCommands = <String, Set<String>>{
  'list': {'action', 'limit', 'before'},
  'get': {'action', 'announcement_id'},
  'publish': {'action', 'operation_id', 'markdown', 'image_ids'},
  'update': {
    'action',
    'operation_id',
    'announcement_id',
    'markdown',
    'image_ids',
  },
  'delete': {'action', 'operation_id', 'announcement_id'},
};
const _announcementMedia = <String>{'image/png', 'image/jpeg', 'image/webp'};
const _groupFields = <String, Set<String>>{
  _recallPath: {_identityField, _conversationField, 'message_id'},
  _announcementsPath: {_identityField, _conversationField, 'command'},
  '$_announcementsPath/publish': {
    _identityField,
    _conversationField,
    'command',
  },
  '$_announcementsPath/update': {_identityField, _conversationField, 'command'},
  '$_announcementsPath/delete': {_identityField, _conversationField, 'command'},
  '$_announcementsPath/images/stage': {
    _identityField,
    _conversationField,
    'filename',
    'mime_type',
    'base64',
  },
  '$_announcementsPath/images/read': {
    _identityField,
    _conversationField,
    'announcement_id',
    'media_id',
    'variant',
  },
  '/v2/groups/create': {
    _identityField,
    'operation_id',
    'name',
    'description',
    'invitees',
    'avatar',
  },
  '/v2/groups/find': {_identityField, 'group_number', 'federation'},
  '/v2/groups/update': {
    _identityField,
    _conversationField,
    'name',
    'description',
    'allow_member_invites',
    'avatar',
    'reset_avatar',
  },
  '/v2/directory/list': {_identityField, 'after_account', 'limit'},
  '/v2/groups/members': {
    _identityField,
    _conversationField,
    'group_ref',
    'cursor',
    'after_account',
    'limit',
  },
  '/v2/groups/invite': {_identityField, _conversationField, 'accounts'},
  '/v2/groups/apply': {_identityField, _conversationField},
  '/v2/groups/leave': {_identityField, _conversationField},
  '/v2/groups/remove_member': {_identityField, _conversationField, 'account'},
  '/v2/groups/dissolve': {_identityField, _conversationField},
  '/v2/notices/list': {_identityField, 'filter', 'cursor', 'limit'},
  '/v2/notices/mark_read': {_identityField, 'notification_id'},
  '/v2/notices/execute_action': {
    _identityField,
    'notification_id',
    'action_id',
  },
};

final _groupIdPattern = RegExp(r'^group:[a-f0-9]{32}$');
final _groupAccountPattern = RegExp(r'^[1-9][0-9]{7}$');
final _noticeIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,200}$');

Map<String, dynamic> _groupRef(_Request request) {
  final ref = request.object(_conversationField, {'type', 'id'});
  final id = ref['id'];
  if (ref['type'] != 'group' ||
      id is! String ||
      !_groupIdPattern.hasMatch(id)) {
    throw request._invalid(_conversationField);
  }
  return ref;
}

void _parseGroupRequest(String path, _Request request, _Args args) {
  final fields = _groupFields[path]!;
  final values = args.values;
  if (path == _recallPath) {
    final ref = request.object(_conversationField, {'type', 'id'});
    values[_conversationField] = ConversationRef.fromJson({
      'type': 'direct',
      ...ref,
    });
    values['message_id'] = request.pattern('message_id', messageIdPattern);
    return;
  }
  if (path == '/v2/groups/members' && request.contains('group_ref')) {
    if (request.contains(_conversationField)) {
      throw request._invalid('group_ref');
    }
    final reference = _federationRef(request, 'group_ref');
    if (reference.type != ConversationType.group) {
      throw request._invalid('group_ref');
    }
    values['group_ref'] = reference;
  } else if (fields.contains(_conversationField)) {
    values[_conversationField] = _groupRef(request);
  }
  if (path.startsWith(_announcementsPath)) {
    _parseAnnouncementRequest(path, request, values);
    return;
  }
  if (fields.contains('limit')) {
    values['limit'] = request.optionalInteger('limit', 1, 100) ?? 50;
  }
  if (fields.contains('after_account')) {
    values['after_account'] = request.contains('after_account')
        ? request.pattern('after_account', RegExp(r'^([1-9][0-9]{7})?$'))
        : '';
  }
  if (fields.contains('notification_id')) {
    values['notification_id'] = request.pattern(
      'notification_id',
      _noticeIdPattern,
    );
  }
  switch (path) {
    case '/v2/groups/create':
      values['operation_id'] = request.operationId('operation_id');
      values['name'] = _groupText(request, 'name', 1, 80);
      values['description'] = request.contains('description')
          ? _groupText(request, 'description', 0, 500)
          : '';
      values['invitees'] = request.contains('invitees')
          ? _groupAccounts(request, 'invitees', 0)
          : <String>[];
      args.avatar = _groupAvatar(request);
    case '/v2/groups/find':
      values['group_number'] = request.pattern(
        'group_number',
        _groupAccountPattern,
      );
      values['federation'] = _federationFlag(request);
    case '/v2/groups/update':
      for (final (field, min, max) in [
        ('name', 1, 80),
        ('description', 0, 500),
      ]) {
        if (request.raw[field] != null) {
          values[field] = _groupText(request, field, min, max);
        }
      }
      if (request.raw['allow_member_invites'] != null) {
        values['allow_member_invites'] = request.boolean(
          'allow_member_invites',
          false,
        );
      }
      args.avatar = _groupAvatar(request);
      final reset = request.boolean('reset_avatar', false);
      if (reset && args.avatar != null) throw request._invalid('avatar');
      values['reset_avatar'] = reset;
    case '/v2/groups/invite':
      values['accounts'] = _groupAccounts(request, 'accounts', 1);
    case '/v2/groups/remove_member':
      values['account'] = request.account('account');
    case '/v2/groups/members':
      if (request.contains('cursor')) {
        if ((values['after_account'] as String).isNotEmpty) {
          throw request._invalid('cursor');
        }
        values['cursor'] = request.opaque('cursor');
      }
    case '/v2/notices/list':
      values['filter'] = request.contains('filter')
          ? request.pattern('filter', RegExp(r'^(all|pending)$'))
          : 'all';
      if (request.raw['cursor'] != null) {
        values['cursor'] = request.pattern('cursor', _noticeIdPattern);
      }
    case '/v2/notices/execute_action':
      values['action_id'] = request.pattern('action_id', _noticeIdPattern);
  }
}

void _parseAnnouncementRequest(
  String path,
  _Request request,
  Map<String, dynamic> values,
) {
  if (path == '$_announcementsPath/images/stage') {
    final filename = request.string('filename')!;
    final mime = request.string('mime_type')!;
    final data = request.string(
      'base64',
      minLength: 4,
      maxLength: ChatApiClient.maxAnnouncementImageBase64,
    )!;
    if (filename.runes.length > 200) throw request._invalid('filename');
    if (!_announcementMedia.contains(mime)) throw request._invalid('mime_type');
    if (!RegExp(r'^[A-Za-z0-9+/]+={0,2}$').hasMatch(data)) {
      throw request._invalid('base64');
    }
    values.addAll({'filename': filename, 'mime_type': mime, 'base64': data});
    return;
  }
  if (path == '$_announcementsPath/images/read') {
    final variant = request.optionalString('variant') ?? 'original';
    if (variant != 'original' && variant != 'thumb') {
      throw request._invalid('variant');
    }
    values.addAll({
      'announcement_id': request.pattern('announcement_id', _noticeIdPattern),
      'media_id': request.pattern('media_id', _noticeIdPattern),
      'variant': variant,
    });
    return;
  }

  final Object? raw = request.raw['command'];
  if (raw is! Map<String, dynamic>) throw request._invalid('command');
  final Object? action = raw['action'];
  final Set<String>? allowed = _announcementCommands[action];
  if (allowed == null ||
      (path == _announcementsPath
          ? action != 'list' && action != 'get'
          : path != '$_announcementsPath/$action')) {
    throw request._invalid('command');
  }
  final command = _Request(request.object('command', allowed), allowed);
  if (allowed.contains('announcement_id')) {
    command.pattern('announcement_id', _noticeIdPattern);
  }
  if (allowed.contains('operation_id')) command.operationId('operation_id');
  if (action == 'list') {
    command.optionalInteger('limit', 1, 100);
    if (raw['before'] != null) {
      const keys = {'created_at', 'id'};
      final cursor = _Request(command.object('before', keys), keys);
      cursor.string('created_at', minLength: 20, maxLength: 32);
      cursor.pattern('id', _noticeIdPattern);
    }
  }
  if (action == 'publish' || action == 'update') {
    final markdown = command.string('markdown', allowEmpty: true)!;
    final images = command.contains('image_ids')
        ? command.list('image_ids', 0, 16)
        : const [];
    if (markdown.runes.length > 20000 ||
        (markdown.trim().isEmpty && images.isEmpty) ||
        images.any((id) => id is! String || !_noticeIdPattern.hasMatch(id)) ||
        images.toSet().length != images.length) {
      throw request._invalid('command');
    }
  }
  values['command'] = raw;
}

String _groupText(_Request request, String field, int min, int max) {
  final value = request.string(field, allowEmpty: true)!.trim();
  final length = value.runes.length;
  if (length < min || length > max) throw request._invalid(field);
  return value;
}

List<String> _groupAccounts(_Request request, String field, int min) {
  final values = request.list(field, min, 100);
  if (values.any(
    (value) => value is! String || !_groupAccountPattern.hasMatch(value),
  )) {
    throw request._invalid(field);
  }
  return values.cast<String>();
}

MediaSource? _groupAvatar(_Request request) {
  if (request.raw['avatar'] == null) return null;
  const sourceKeys = {'base64', 'path', 'url'};
  final value = request.object('avatar', {
    ...sourceKeys,
    'mime_type',
    'filename',
  });
  if (value['mime_type'] is! String ||
      value['filename'] is! String ||
      sourceKeys.where((key) => value[key] != null).length != 1 ||
      sourceKeys.any((key) => value[key] != null && value[key] is! String)) {
    throw request._invalid('avatar');
  }
  return MediaSource.fromJson(value);
}

Future<Map<String, dynamic>> _dispatchGroup(
  String path,
  ChatService chat,
  AuthIdentity captured,
  _Args args,
) async {
  final values = args.values;
  ConversationRef target() =>
      ConversationRef.fromJson(values[_conversationField], requireGroup: true);
  if (path == _recallPath) {
    return chat.recallMessage(
      captured,
      values[_conversationField] as ConversationRef,
      values['message_id'] as String,
    );
  }
  if (path == '/v2/groups/find' && values['federation'] == true) {
    final api = chat.applicationApi;
    if (api == null) throw upstreamMalformed;
    return api.resolveDirectoryNumber(
      token: captured.token,
      number: values['group_number'] as String,
      type: ConversationType.group,
    );
  }
  if (path == '/v2/groups/members' &&
      (values['group_ref'] != null || values['cursor'] != null)) {
    final api = chat.applicationApi;
    if (api == null) throw upstreamMalformed;
    final reference = values['group_ref'] as FederationRef?;
    final afterAccount = values['after_account'] as String;
    final limit = values['limit'] as int;
    final items = <Map<String, dynamic>>[];
    var cursor = values['cursor'] as String?;
    final visited = <String>{?cursor};
    do {
      final page = await api.directoryGroupMembers(
        token: captured.token,
        reference: reference,
        conversation: reference == null ? target() : null,
        cursor: cursor,
        limit: limit - items.length,
      );
      items.addAll(
        ChatDeliveryRemote.jsonItems(page).where(
          (member) => (member['account'] as String).compareTo(afterAccount) > 0,
        ),
      );
      cursor = page['next_cursor'] as String?;
      if (cursor != null && !visited.add(cursor)) throw upstreamMalformed;
    } while (cursor != null && items.length < limit);
    return {'items': items, 'next_cursor': cursor};
  }
  final service = chat.groups;
  if (path.startsWith('$_announcementsPath/images/')) {
    return chat.api.groupAnnouncementImage(
      token: captured.token,
      conversation: target(),
      stage: path.endsWith('/stage'),
      fields: Map<String, dynamic>.of(values)..remove(_conversationField),
    );
  }
  if (path.startsWith(_announcementsPath)) {
    return chat.api.groupAnnouncementCommand(
      token: captured.token,
      conversation: target(),
      command: values['command'] as Map<String, dynamic>,
    );
  }
  final result = switch (path) {
    '/v2/groups/create' => (await service.createGroup(
      captured: captured,
      operationId: values['operation_id'] as String,
      name: values['name'] as String,
      description: values['description'] as String,
      invitees: values['invitees'] as List<String>,
      avatar: args.avatar,
    )).toJson(),
    '/v2/groups/find' => (await service.findGroup(
      values['group_number'] as String,
      captured: captured,
    )).toJson(),
    '/v2/groups/update' => (await service.updateGroup(
      captured: captured,
      conversation: target(),
      name: values['name'] as String?,
      description: values['description'] as String?,
      allowMemberInvites: values['allow_member_invites'] as bool?,
      resetAvatar: values['reset_avatar'] as bool,
      avatar: args.avatar,
    )).toJson(),
    '/v2/directory/list' => (await service.listDirectory(
      captured: captured,
      afterAccount: values['after_account'] as String,
      limit: values['limit'] as int,
    )).toJson(),
    '/v2/groups/members' => (await service.listGroupMembers(
      captured: captured,
      conversation: target(),
      afterAccount: values['after_account'] as String,
      limit: values['limit'] as int,
    )).toJson(),
    '/v2/groups/invite' => (await service.inviteToGroup(
      captured: captured,
      conversation: target(),
      accounts: values['accounts'] as List<String>,
    )).toJson(),
    '/v2/groups/apply' => (await service.applyToGroup(
      captured: captured,
      conversation: target(),
    )).toJson(),
    '/v2/groups/leave' => (await service.leaveGroup(
      captured: captured,
      conversation: target(),
    )).toJson(),
    '/v2/groups/remove_member' => (await service.removeGroupMember(
      captured: captured,
      conversation: target(),
      account: values['account'] as String,
    )).toJson(),
    '/v2/groups/dissolve' => (await service.dissolveGroup(
      captured: captured,
      conversation: target(),
    )).toJson(),
    '/v2/notices/list' => (await service.listNotices(
      captured: captured,
      filter: values['filter'] == 'pending'
          ? NoticeFilter.pending
          : NoticeFilter.all,
      cursor: values['cursor'] as String?,
      limit: values['limit'] as int,
    )).toJson(),
    '/v2/notices/mark_read' => (await service.markNoticeRead(
      values['notification_id'] as String,
      captured: captured,
    )).toJson(),
    '/v2/notices/execute_action' => (await service.executeNoticeAction(
      captured: captured,
      notificationId: values['notification_id'] as String,
      actionId: values['action_id'] as String,
    )).toJson(),
    _ => throw StateError('Unregistered group route'),
  };
  return result;
}

bool _federationFlag(_Request request) {
  if (!request.contains('federation')) return false;
  if (request.raw['federation'] != true) throw request._invalid('federation');
  return true;
}
