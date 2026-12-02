import 'dart:async';

import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/auth_models.dart';
import '../../models/chat_models.dart';
import '../../services/chat_service.dart';
import '../../services/profile_service.dart';
import '../profile/profile_panel.dart';
import '../widgets/app_search_field.dart';
import '../widgets/app_status.dart';
import 'user_identity_row.dart';

Future<List<ChatUser>?> openUserDirectoryPicker(
  BuildContext context, {
  required ChatService chat,
  required ProfileGateway profile,
  Set<String> excludedAccounts = const <String>{},
  bool allowEmpty = true,
  VoidCallback? onSessionExpired,
}) => openProfileSurface<List<ChatUser>>(
  context,
  label: '选择用户',
  builder: (_) => UserDirectoryPicker(
    chat: chat,
    profile: profile,
    excludedAccounts: excludedAccounts,
    allowEmpty: allowEmpty,
    onSessionExpired: onSessionExpired,
  ),
);

Future<void> openFindUserDialog(
  BuildContext context, {
  required ChatService chat,
  required ProfileGateway profile,
  required Future<void> Function(ChatUser user) onOpenDirectChat,
  VoidCallback? onSessionExpired,
}) async {
  final ChatUser? user = await openProfileSurface<ChatUser>(
    context,
    label: '找用户',
    builder: (_) => UserDirectoryPicker(
      chat: chat,
      profile: profile,
      findUser: true,
      onSessionExpired: onSessionExpired,
    ),
  );
  if (user != null && context.mounted) await onOpenDirectChat(user);
}

class UserDirectoryPicker extends StatefulWidget {
  const UserDirectoryPicker({
    super.key,
    required this.chat,
    required this.profile,
    this.excludedAccounts = const <String>{},
    this.allowEmpty = true,
    this.findUser = false,
    this.onSessionExpired,
  });

  final ChatService chat;
  final ProfileGateway profile;
  final Set<String> excludedAccounts;
  final bool allowEmpty;
  final bool findUser;
  final VoidCallback? onSessionExpired;

  static const Key confirmKey = Key('directory-confirm');
  static const Key searchKey = Key('directory-search');
  static const Key retryKey = Key('directory-retry');
  static const Key listKey = Key('directory-list');

  @override
  State<UserDirectoryPicker> createState() => _UserDirectoryPickerState();
}

class _UserDirectoryPickerState extends State<UserDirectoryPicker> {
  List<ChatUser> _users = <ChatUser>[];
  final Map<String, ChatUser> _selected = <String, ChatUser>{};
  String _query = '';
  String? _error;
  bool _loading = true;
  Timer? _debounce;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _debounce?.cancel();
    super.dispose();
  }

  void _search(String value) {
    final String query = value.trim();
    if (query == _query) return;
    if (!widget.chat.api.application) {
      setState(() => _query = query);
      return;
    }
    _query = query;
    _request += 1;
    _debounce?.cancel();
    setState(() {
      _loading = true;
      _error = null;
    });
    _debounce = Timer(const Duration(milliseconds: 200), _load);
  }

  Future<void> _load() async {
    final int request = ++_request;
    final String query = _query;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final Map<String, ChatUser> users = <String, ChatUser>{};
      final Set<String> cursors = <String>{};
      final bool application = widget.chat.api.application;
      String? cursor;
      do {
        final UserPage page = application && query.isNotEmpty
            ? await widget.chat.searchUsers(query: query, cursor: cursor)
            : await widget.chat.listUsers(
                afterAccount: cursor ?? '',
                limit: 100,
              );
        if (!mounted || request != _request) return;
        for (final ChatUser user in page.items) {
          final bool isSelf = application
              ? user.conversation == null
              : user.account == widget.chat.selfAccount;
          if (!isSelf && !widget.excludedAccounts.contains(user.identityKey)) {
            users[user.identityKey] = user;
          }
        }
        cursor = page.nextCursor;
        if (cursor != null && !cursors.add(cursor)) {
          throw const FormatException('user cursor did not advance');
        }
      } while (cursor != null);
      setState(() {
        _users = users.values.toList(growable: false);
        if (!application) {
          _users.sort((a, b) => a.account.compareTo(b.account));
        }
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = error is AuthFailure ? error.message : '用户目录加载失败，请重试';
      });
      if (error is AuthFailure && error.status == 401) {
        widget.onSessionExpired?.call();
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final int count = _selected.length;
    final String query = _query.toLowerCase();
    final List<ChatUser> visible = widget.chat.api.application
        ? _users
        : _users
              .where(
                (user) =>
                    user.account.contains(query) ||
                    user.username.toLowerCase().contains(query),
              )
              .toList(growable: false);
    return Material(
      color: AppColors.paper,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          AppBar(
            title: Text(widget.findUser ? '找用户' : '选择用户'),
            leading: CloseButton(onPressed: () => Navigator.of(context).pop()),
          ),
          Padding(
            padding: const EdgeInsets.all(AppSpacing.md),
            child: AppSearchField(
              key: UserDirectoryPicker.searchKey,
              label: '昵称或BB号',
              onChanged: _search,
              onSubmitted: widget.chat.api.application
                  ? (_) {
                      _debounce?.cancel();
                      unawaited(_load());
                    }
                  : null,
            ),
          ),
          Expanded(
            child: _loading
                ? const AppStatusView(message: '正在载入用户', loading: true)
                : _error != null
                ? AppStatusView(
                    message: _error!,
                    action: TextButton(
                      key: UserDirectoryPicker.retryKey,
                      onPressed: _load,
                      child: const Text('重试'),
                    ),
                  )
                : visible.isEmpty
                ? AppStatusView(
                    message: _query.isEmpty ? '暂无可选择的用户' : '没有匹配的用户',
                  )
                : ListView.builder(
                    key: UserDirectoryPicker.listKey,
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final ChatUser user = visible[index];
                      final String id = user.identityKey;
                      return UserIdentityRow(
                        key: ValueKey<String>(id),
                        user: user,
                        profile: widget.profile,
                        onOpenChat: widget.findUser
                            ? () => Navigator.of(context).pop(user)
                            : null,
                        trailing: widget.findUser
                            ? TextButton(
                                onPressed: () =>
                                    Navigator.of(context).pop(user),
                                style: TextButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: AppSpacing.sm,
                                    vertical: AppSpacing.sm,
                                  ),
                                ),
                                child: const Text('发消息'),
                              )
                            : null,
                        selected: widget.findUser
                            ? null
                            : _selected.containsKey(id),
                        onSelected: widget.findUser
                            ? null
                            : (value) => setState(() {
                                if (value) {
                                  _selected[id] = user;
                                } else {
                                  _selected.remove(id);
                                }
                              }),
                      );
                    },
                  ),
          ),
          if (!widget.findUser)
            Padding(
              padding: const EdgeInsets.all(AppSpacing.md),
              child: FilledButton(
                key: UserDirectoryPicker.confirmKey,
                onPressed:
                    _loading ||
                        _error != null ||
                        (!widget.allowEmpty && count == 0)
                    ? null
                    : () =>
                          Navigator.of(context).pop(_selected.values.toList()),
                child: Text(
                  count == 0
                      ? (widget.allowEmpty ? '跳过，暂不邀请' : '请选择用户')
                      : '确认选择（$count）',
                ),
              ),
            ),
        ],
      ),
    );
  }
}
