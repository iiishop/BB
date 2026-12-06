import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../../app.dart';
import '../../models/chat_models.dart';
import '../../services/profile_service.dart';
import '../../services/avatar_reads.dart';
import '../../services/chat_service.dart';
import '../widgets/app_list_row.dart';
import '../widgets/profile_avatar.dart';
import 'chat_format.dart';
import 'directory_name.dart';

/// Identity only: directory and member lists never inherit chat previews,
/// ordering, unread counts or view acknowledgements from UsersListView.
class UserIdentityRow extends StatelessWidget {
  const UserIdentityRow({
    super.key,
    required this.user,
    required this.profile,
    this.onOpenChat,
    this.selected,
    this.onSelected,
    this.trailing,
    this.chat,
  });

  final ChatUser user;
  final ProfileGateway profile;
  final VoidCallback? onOpenChat;
  final bool? selected;
  final ValueChanged<bool>? onSelected;
  final Widget? trailing;
  final ChatService? chat;

  static Key rowKey(String account) => ValueKey('identity-row-$account');

  @override
  Widget build(BuildContext context) {
    final bool desktop = switch (defaultTargetPlatform) {
      TargetPlatform.windows ||
      TargetPlatform.linux ||
      TargetPlatform.macOS => true,
      _ => false,
    };
    final VoidCallback? select = onSelected == null
        ? null
        : () => onSelected!(!(selected ?? false));
    return Semantics(
      selected: selected,
      hint: onOpenChat == null ? null : (desktop ? '双击进入私聊' : '点击进入私聊'),
      child: Material(
        key: rowKey(user.identityKey),
        color: selected == true ? AppColors.accentSoft : Colors.transparent,
        child: AppListRow(
          semanticTap: onOpenChat,
          onKeyboardActivate: desktop && selected == null ? onOpenChat : null,
          onTap: select ?? (desktop ? null : onOpenChat),
          onDoubleTap: desktop && selected == null ? onOpenChat : null,
          padding: const EdgeInsetsDirectional.fromSTEB(
            AppSpacing.md,
            AppSpacing.smPlus,
            AppSpacing.sm,
            AppSpacing.smPlus,
          ),
          gap: AppSpacing.smPlus,
          leading: UserIdentityAvatar(
            user: user,
            profile: profile,
            online: user.presence == Presence.online,
            size: 40,
          ),
          main: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              DirectoryName(
                name: user.username,
                number: user.account,
                reference: user.userRef,
                chat: chat,
                maxLines: 2,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              DefaultTextStyle.merge(
                style: Theme.of(context).textTheme.bodySmall,
                child: Wrap(
                  spacing: AppSpacing.xs,
                  children: [
                    Text('BB号 ${user.account}'),
                    Text(user.presence == Presence.online ? '· 在线' : '· 离线'),
                  ],
                ),
              ),
            ],
          ),
          trailing: selected == null
              ? trailing
              : Padding(
                  padding: const EdgeInsets.only(right: AppSpacing.sm),
                  child: Checkbox(
                    value: selected,
                    onChanged: onSelected == null
                        ? null
                        : (bool? value) => onSelected!(value!),
                    semanticLabel: '选择 ${user.username}',
                  ),
                ),
        ),
      ),
    );
  }
}

/// Shared identity avatar for the conversation list and directory rows. Bytes
/// still come from the existing authorized ProfileGateway thumbnail cache.
class UserIdentityAvatar extends StatefulWidget {
  const UserIdentityAvatar({
    super.key,
    required this.user,
    required this.profile,
    required this.online,
    required this.size,
    this.avatarKey,
    this.presenceKey,
  });

  final ChatUser user;
  final ProfileGateway profile;
  final bool online;
  final double size;
  final Key? avatarKey;
  final Key? presenceKey;

  @override
  State<UserIdentityAvatar> createState() => _UserIdentityAvatarState();
}

class _UserIdentityAvatarState extends State<UserIdentityAvatar> {
  AvatarObservation? _observation;
  Uint8List? _avatar;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant UserIdentityAvatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changedTarget =
        oldWidget.user.identityKey != widget.user.identityKey ||
        oldWidget.profile != widget.profile;
    if (changedTarget) _avatar = null;
    if (changedTarget ||
        oldWidget.user.avatarUrl != widget.user.avatarUrl ||
        oldWidget.user.avatarVersion != widget.user.avatarVersion) {
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    _observation?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    _observation?.cancel();
    final user = widget.user;
    final observation = widget.profile.watchAvatar(
      account: user.account,
      directoryUser: user.userId != null ? user : null,
      thumb: true,
      changed: (bytes) {
        if (mounted && !identical(_avatar, bytes)) {
          setState(() => _avatar = bytes);
        }
      },
    );
    _observation = observation;
    try {
      await observation.settled;
    } catch (_) {
      // Avatar availability is independent from the directory row.
    }
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.online ? '在线' : '离线',
    child: Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        KeyedSubtree(
          key: ValueKey(widget.user.identityKey),
          child: AvatarFace(
            key: widget.avatarKey,
            size: widget.size,
            bytes: _avatar,
            initials: initialsOf(widget.user.username),
            outlined: true,
          ),
        ),
        if (widget.online)
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              key: widget.presenceKey,
              width: 13,
              height: 13,
              decoration: BoxDecoration(
                color: AppColors.success,
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.paper, width: 2),
              ),
            ),
          ),
      ],
    ),
  );
}
