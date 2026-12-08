import 'dart:async';
import 'dart:convert';

import 'package:dart_markdown/dart_markdown.dart' as md;
import 'package:flutter/material.dart';

import '../../app.dart';
import '../widgets/anchored_focus_menu.dart';
import '../widgets/anchored_menu_actions.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../services/chat_api_client.dart';
import '../../services/chat_markdown_syntax.dart';
import '../../services/chat_service.dart';
import 'chat_markdown.dart';
import 'markdown_focus_editor.dart';
import 'media_actions.dart';

class GroupAnnouncement {
  GroupAnnouncement.fromJson(Map<String, dynamic> json)
    : id = json['id'] as String,
      markdown = json['markdown'] as String,
      createdAt = json['created_at'] as String,
      updatedAt = json['updated_at'] as String,
      images = (json['images'] as List).map(Attachment.fromJson).toList();

  final String id;
  final String markdown;
  final String createdAt;
  final String updatedAt;
  final List<Attachment> images;
  String get title => markdown.trim().isEmpty
      ? '图片公告'
      : markdown.trim().split('\n').first.replaceFirst(RegExp(r'^#+\s*'), '');
}

Future<Map<String, dynamic>> _command(
  ChatService chat,
  ConversationRef conversation,
  Map<String, dynamic> args,
) async {
  final identity = chat.session.identity;
  if (identity == null) throw unauthenticated;
  final result = await chat.api.groupAnnouncementCommand(
    token: identity.token,
    conversation: conversation,
    command: args,
  );
  if (!chat.session.isCurrent(identity)) throw unauthenticated;
  return result;
}

Future<GroupAnnouncement?> latestGroupAnnouncement(
  ChatService chat,
  ConversationRef conversation,
) async {
  final response = await _command(chat, conversation, {
    'action': 'list',
    'limit': 1,
  });
  final items = response['items'] as List;
  return items.isEmpty
      ? null
      : GroupAnnouncement.fromJson(items.first as Map<String, dynamic>);
}

class GroupAnnouncementText extends StatelessWidget {
  const GroupAnnouncementText(this.text, {super.key, this.lines = 1});
  final String text;
  final int lines;

  @override
  Widget build(BuildContext context) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (bounds) => LinearGradient(
      colors: const [Colors.black, Colors.transparent],
      stops: [(1 - 28 / bounds.width).clamp(0.0, 1.0), 1],
    ).createShader(bounds),
    child: Text(
      text,
      maxLines: lines,
      overflow: TextOverflow.clip,
      style: Theme.of(context).textTheme.bodySmall?.copyWith(fontSize: 13),
    ),
  );
}

class GroupAnnouncementSummary extends StatefulWidget {
  const GroupAnnouncementSummary({
    super.key,
    required this.chat,
    required this.conversation,
    required this.owner,
  });
  final ChatService chat;
  final ConversationRef conversation;
  final bool owner;

  @override
  State<GroupAnnouncementSummary> createState() =>
      _GroupAnnouncementSummaryState();
}

class _GroupAnnouncementSummaryState extends State<GroupAnnouncementSummary> {
  StreamSubscription<ServerEvent>? _events;
  GroupAnnouncement? _latest;
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    widget.chat.session.addIdentityListener(_clear);
    _events = widget.chat.chatChanges.listen((event) {
      if (event.conversation == widget.conversation &&
          (event.type == 'group.announcement_changed' ||
              event.isAccessChanged)) {
        if (event.isAccessChanged || event.action == 'delete') _clear();
        unawaited(_load());
      }
    });
    unawaited(_load());
  }

  void _clear() {
    _ticket++;
    if (mounted) setState(() => _latest = null);
  }

  Future<void> _load() async {
    final ticket = ++_ticket;
    try {
      final item = await latestGroupAnnouncement(
        widget.chat,
        widget.conversation,
      );
      if (mounted && ticket == _ticket) setState(() => _latest = item);
    } on AuthFailure catch (failure) {
      if (mounted && ticket == _ticket && failure.deniesAccess) _clear();
    }
  }

  @override
  void dispose() {
    widget.chat.session.removeIdentityListener(_clear);
    unawaited(_events?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final item = _latest;
    if (item == null) return const SizedBox.shrink();
    return ListTile(
      leading: const Icon(Icons.campaign_outlined),
      title: const Text('群公告'),
      subtitle: GroupAnnouncementText(item.markdown, lines: 3),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: () async {
        await openGroupAnnouncements(
          context,
          chat: widget.chat,
          conversation: widget.conversation,
          owner: widget.owner,
          announcementId: item.id,
        );
        if (mounted) await _load();
      },
    );
  }
}

Future<void> openGroupAnnouncements(
  BuildContext context, {
  required ChatService chat,
  required ConversationRef conversation,
  required bool owner,
  String? announcementId,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) => _GroupAnnouncementsPage(
      chat: chat,
      conversation: conversation,
      owner: owner,
      initialId: announcementId,
    ),
  ),
);

class _GroupAnnouncementsPage extends StatefulWidget {
  const _GroupAnnouncementsPage({
    required this.chat,
    required this.conversation,
    required this.owner,
    this.initialId,
  });
  final ChatService chat;
  final ConversationRef conversation;
  final bool owner;
  final String? initialId;

  @override
  State<_GroupAnnouncementsPage> createState() =>
      _GroupAnnouncementsPageState();
}

class _GroupAnnouncementsPageState extends State<_GroupAnnouncementsPage> {
  final _items = <GroupAnnouncement>[];
  Map<String, dynamic>? _cursor;
  GroupAnnouncement? _selected;
  StreamSubscription<ServerEvent>? _changes;
  bool _history = false;
  bool _loading = false;
  bool _mutating = false;
  String? _error;
  int _loadId = 0;

  @override
  void initState() {
    super.initState();
    _changes = widget.chat.chatChanges.listen((event) {
      if (event.conversation != widget.conversation) return;
      if (event.type == 'group.announcement_changed' || event.isAccessChanged) {
        final preferred = _selected?.id;
        if (_selected?.id == event.announcementId || event.isAccessChanged) {
          setState(() => _selected = null);
        }
        unawaited(_load(preferred: preferred));
      }
    });
    widget.chat.session.addIdentityListener(_identityChanged);
    unawaited(_load(preferred: widget.initialId));
  }

  void _identityChanged() {
    if (!mounted) return;
    _loadId++;
    setState(() {
      _selected = null;
      _items.clear();
      _cursor = null;
      _loading = false;
      _error = '登录状态已变化';
    });
  }

  @override
  void dispose() {
    widget.chat.session.removeIdentityListener(_identityChanged);
    unawaited(_changes?.cancel());
    super.dispose();
  }

  Future<Map<String, dynamic>> _request(Map<String, dynamic> args) =>
      _command(widget.chat, widget.conversation, args);

  Future<void> _load({String? preferred, bool append = false}) async {
    final ticket = ++_loadId;
    final target = preferred ?? _selected?.id;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await _request({
        'action': 'list',
        'limit': 30,
        if (append) 'before': _cursor,
      });
      final items = (result['items'] as List)
          .cast<Map<String, dynamic>>()
          .map(GroupAnnouncement.fromJson)
          .toList();
      GroupAnnouncement? detail;
      if (!append &&
          target != null &&
          !items.any((item) => item.id == target)) {
        try {
          final answer = await _request({
            'action': 'get',
            'announcement_id': target,
          });
          detail = GroupAnnouncement.fromJson(
            answer['announcement'] as Map<String, dynamic>,
          );
        } on AuthFailure catch (failure) {
          if (failure.status != 404) rethrow;
        }
      }
      if (!mounted || ticket != _loadId) return;
      setState(() {
        if (!append) _items.clear();
        _items.addAll(items);
        _cursor = result['next_cursor'] as Map<String, dynamic>?;
        _selected =
            detail ??
            _items.where((item) => item.id == target).firstOrNull ??
            _items.firstOrNull;
      });
    } on AuthFailure catch (failure) {
      if (!mounted || ticket != _loadId) return;
      setState(() {
        if (failure.deniesAccess) {
          _items.clear();
          _selected = null;
        }
        _error = failure.deniesAccess ? '当前无法读取群公告' : '读取群公告失败';
      });
    } finally {
      if (mounted && ticket == _loadId) setState(() => _loading = false);
    }
  }

  Future<void> _edit(GroupAnnouncement? value) async {
    final saved = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (_) => _GroupAnnouncementEditor(
          chat: widget.chat,
          conversation: widget.conversation,
          announcement: value,
        ),
      ),
    );
    if (mounted && saved != null) {
      setState(() => _history = false);
      await _load(preferred: saved);
    }
  }

  Future<void> _delete(GroupAnnouncement item) async {
    if (!widget.owner || _mutating || _selected?.id != item.id) return;
    setState(() => _mutating = true);
    try {
      await _request({
        'action': 'delete',
        'announcement_id': item.id,
        'operation_id': 'announcement-delete-${item.id}',
      });
      if (!mounted) return;
      setState(() => _selected = null);
      await _load();
    } on AuthFailure {
      if (mounted) setState(() => _error = '删除公告失败');
    } finally {
      if (mounted) setState(() => _mutating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final desktop = MediaQuery.sizeOf(context).width >= 720;
    return Scaffold(
      appBar: AppBar(
        title: Text(_history && !desktop ? '全部公告' : '群公告'),
        actions: [
          if (!desktop && !_history)
            TextButton(
              onPressed: () => setState(() => _history = true),
              child: const Text('全部公告'),
            ),
          if (widget.owner && (desktop || _history || selected == null))
            TextButton(onPressed: () => _edit(null), child: const Text('新建')),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            if (_loading) const LinearProgressIndicator(minHeight: 2),
            if (_error != null)
              ListTile(
                title: Text(_error!),
                trailing: TextButton(onPressed: _load, child: const Text('重试')),
              ),
            Expanded(
              child: desktop
                  ? Row(
                      children: [
                        SizedBox(width: 264, child: _list()),
                        const VerticalDivider(width: 1),
                        Expanded(child: _detail(selected)),
                      ],
                    )
                  : _history
                  ? _list()
                  : _detail(selected),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list() => ListView(
    children: [
      for (final item in _items)
        ListTile(
          title: Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(item.createdAt.split('T').first),
          selected: item.id == _selected?.id,
          onTap: () => setState(() {
            _selected = item;
            _history = false;
          }),
        ),
      if (_cursor != null)
        TextButton(
          onPressed: _loading ? null : () => _load(append: true),
          child: const Text('更多公告'),
        ),
    ],
  );

  Widget _detail(GroupAnnouncement? item) {
    if (item == null) {
      return Center(child: Text(_loading ? '正在读取公告…' : '暂无公告'));
    }
    final theme = Theme.of(context).textTheme;
    final nodes = chatMarkdown().parse(item.markdown);
    final leading = nodes.firstOrNull;
    final hasHeading =
        leading is md.Element &&
        (leading.type == 'atxHeading' || leading.type == 'setextHeading') &&
        leading.attributes['level'] == '1';
    Widget article(Widget? trigger) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (trigger != null)
          Align(alignment: AlignmentDirectional.centerEnd, child: trigger),
        if (hasHeading)
          ChatMarkdown(nodes: [leading], style: theme.bodyLarge!)
        else
          Text(item.title, style: theme.titleLarge),
        Text(item.createdAt.split('T').first, style: theme.bodySmall),
        const SizedBox(height: AppSpacing.md),
        ChatMarkdown(
          nodes: hasHeading ? nodes.sublist(1) : nodes,
          style: theme.bodyLarge!,
        ),
        for (final image in item.images)
          _AnnouncementPicture(
            key: ValueKey((item.id, item.updatedAt, image.mediaId)),
            chat: widget.chat,
            conversation: widget.conversation,
            announcementId: item.id,
            image: image,
          ),
      ],
    );
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640),
        child: ListView(
          key: ValueKey(item.id),
          padding: const EdgeInsets.all(AppSpacing.lg),
          children: [
            if (!widget.owner)
              article(null)
            else
              AnchoredFocusMenu<_AnnouncementPanel>(
                label: '公告管理',
                focusRadius: BorderRadius.circular(AppRadius.card),
                focusColor: AppColors.paper,
                dangerPanel: _AnnouncementPanel.delete,
                objectBuilder: (_, trigger, _) => article(trigger),
                triggerBuilder: (_, focus, menu) => OutlinedButton.icon(
                  key: const Key('group-announcement-actions'),
                  focusNode: focus,
                  icon: const Icon(Icons.more_horiz_rounded),
                  label: const Text('管理公告'),
                  onPressed: _mutating ? null : menu.toggle,
                ),
                panelBuilder: (_, panel, menu) =>
                    panel == _AnnouncementPanel.delete
                    ? AnchoredMenuConfirmation(
                        title: '删除群公告？',
                        message: '删除后群成员将无法再查看此公告和配图。',
                        confirmLabel: '删除',
                        danger: true,
                        onBack: menu.back,
                        onConfirm: _mutating
                            ? null
                            : () {
                                menu.dismiss();
                                unawaited(_delete(item));
                              },
                      )
                    : Column(
                        children: [
                          AnchoredMenuAction(
                            label: '编辑',
                            icon: Icons.edit_outlined,
                            onPressed: _mutating
                                ? null
                                : () {
                                    menu.dismiss(restoreFocus: false);
                                    unawaited(_edit(item));
                                  },
                          ),
                          AnchoredMenuAction(
                            label: '删除',
                            icon: Icons.delete_outline,
                            danger: true,
                            onPressed: _mutating
                                ? null
                                : () =>
                                      menu.showPanel(_AnnouncementPanel.delete),
                          ),
                        ],
                      ),
              ),
          ],
        ),
      ),
    );
  }
}

enum _AnnouncementPanel { delete }

class _AnnouncementPicture extends StatefulWidget {
  const _AnnouncementPicture({
    super.key,
    required this.chat,
    required this.conversation,
    required this.announcementId,
    required this.image,
  });
  final ChatService chat;
  final ConversationRef conversation;
  final String announcementId;
  final Attachment image;

  @override
  State<_AnnouncementPicture> createState() => _AnnouncementPictureState();
}

class _AnnouncementPictureState extends State<_AnnouncementPicture> {
  MemoryImage? _provider;
  late final Future<MemoryImage?> _loading = _load();

  Future<MemoryImage?> _load() async {
    final identity = widget.chat.session.identity;
    if (identity == null) return null;
    final response = await widget.chat.api.groupAnnouncementImage(
      token: identity.token,
      conversation: widget.conversation,
      stage: false,
      fields: {
        'announcement_id': widget.announcementId,
        'media_id': widget.image.mediaId,
      },
    );
    if (!mounted || !widget.chat.session.isCurrent(identity)) return null;
    return _provider = MemoryImage(base64Decode(response['base64'] as String));
  }

  @override
  void dispose() {
    unawaited(_provider?.evict());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: _loading,
    builder: (context, snapshot) => snapshot.hasData
        ? Padding(
            padding: const EdgeInsets.only(top: AppSpacing.md),
            child: Image(
              image: snapshot.data!,
              semanticLabel: widget.image.filename,
            ),
          )
        : Text(snapshot.hasError ? '图片暂不可用' : '正在读取图片…'),
  );
}

class _GroupAnnouncementEditor extends StatefulWidget {
  const _GroupAnnouncementEditor({
    required this.chat,
    required this.conversation,
    this.announcement,
  });
  final ChatService chat;
  final ConversationRef conversation;
  final GroupAnnouncement? announcement;

  @override
  State<_GroupAnnouncementEditor> createState() =>
      _GroupAnnouncementEditorState();
}

class _GroupAnnouncementEditorState extends State<_GroupAnnouncementEditor> {
  late final _draft = TextEditingController(
    text: widget.announcement?.markdown,
  );
  final _focus = FocusNode();
  late final _images = [...?widget.announcement?.images];
  String? _operation;
  String? _lastPayload;
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _draft.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _pickImage() async {
    setState(() => _busy = true);
    try {
      final identity = widget.chat.session.identity;
      if (identity == null) throw unauthenticated;
      final picked = await MediaActions.pick(MediaPickKind.image);
      if (picked == null || !mounted) return;
      final response = await widget.chat.api.groupAnnouncementImage(
        token: identity.token,
        conversation: widget.conversation,
        stage: true,
        fields: {
          'filename': picked.filename,
          'mime_type': picked.mimeType,
          'base64': base64Encode(picked.bytes),
        },
      );
      if (!mounted || !widget.chat.session.isCurrent(identity)) return;
      setState(() {
        _images.add(Attachment.fromJson(response));
        _error = null;
      });
    } on AuthFailure {
      if (mounted) setState(() => _error = '图片无法上传，请选择 PNG、JPEG 或 WebP');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    final markdown = _draft.text;
    if (markdown.trim().isEmpty && _images.isEmpty) {
      setState(() => _error = '请输入公告正文或添加图片');
      return;
    }
    final ids = _images.map((item) => item.mediaId).toList();
    final payload = jsonEncode([markdown, ids]);
    if (payload != _lastPayload) {
      _lastPayload = payload;
      _operation = 'announcement-${DateTime.now().microsecondsSinceEpoch}';
    }
    setState(() => _busy = true);
    try {
      final response = await _command(widget.chat, widget.conversation, {
        'action': widget.announcement == null ? 'publish' : 'update',
        'operation_id': _operation,
        if (widget.announcement != null)
          'announcement_id': widget.announcement!.id,
        'markdown': markdown,
        'image_ids': ids,
      });
      if (mounted) {
        Navigator.of(context)
            .pop((response['announcement'] as Map)['id'] as String);
      }
    } on AuthFailure {
      if (mounted) setState(() => _error = '保存公告失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.announcement == null ? '新建公告' : '编辑公告'),
      actions: [
        TextButton(onPressed: _busy ? null : _save, child: const Text('保存')),
      ],
    ),
    body: SafeArea(
      child: ListView(
        padding: const EdgeInsets.all(AppSpacing.md),
        children: [
          if (_error != null)
            Text(_error!, style: const TextStyle(color: AppColors.danger)),
          MarkdownFocusEditor(
            draft: _draft,
            focusNode: _focus,
            enabled: !_busy,
          ),
          Wrap(
            spacing: AppSpacing.sm,
            children: [
              for (final item in _images)
                InputChip(
                  label: Text(item.filename),
                  onDeleted: _busy
                      ? null
                      : () => setState(() => _images.remove(item)),
                ),
              OutlinedButton.icon(
                onPressed: _busy || _images.length >= 16 ? null : _pickImage,
                icon: const Icon(Icons.add_photo_alternate_outlined),
                label: const Text('添加图片'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
