# 跨服注销、继任与解散

同一个业务事务提交本地注销或解散，以及待伙伴读取的生命周期记录。用户、群、收件人和同步游标均按实例身份及稳定本地 ID 定位。BB 号、群号和域名用于展示或寻址。

## 应用入口

- 本人调用 `POST /me/account/delete`，Bearer 授权，传入 `{"confirm_account":"12345678"}`。本机管理端保留 `POST /admin/api/users/{account}/delete` 和 `POST /admin/api/groups/{group_number}/dissolve`，沿用 DEA-538 的 Cookie、CSRF 和号码确认。注销和管理员解散成功返回 204。
- 本服原群主调用既有 `POST /chat/groups/dissolve`。跨服界面也可提交 `POST /chat/federation/groups/dissolve`，正文为 `{"group":{"instance_id":"…","group_id":"group:…"}}`，成功返回 `{"group":{…},"dissolved":true}`。群主权限在群归属服核定，管理员也可从归属服执行解散。相同群主可重试同一解散，得到同一成功结果而只生成一组通知。
- `POST /chat/federation/groups/members` 的 `role=owner` 和稳定 `user` 引用表示继任者。通过 `POST /chat/federation/groups/applications`（`group`、可选 `before_request_id`、`limit`）读取该群的待审批请求，使用既有 `/groups/decide` 和 `/groups/remove` 处理。归属服上的群主仍可继续使用既有单服审批和移出入口。非群主在按群查询、审批、移出或解散时返回 403。
- 群主注销由群归属服选最早仍在群的成员继任。所有者可属于另一实例，群的存储和权限决定均留在原归属服。成员可读区间、消息顺序及历史作者引用保持原值。离开后再加入以本次成员资格开始的位置和顺序参与比较。升级前的远端成员记录缺少与本地成员的精确先后信息，同一消息位置按本地历史先序及远端首次记录顺序确定。当前候选开始记录同位置下的加入顺序。
- 通知复用 `POST /chat/notices/list` 与既有 `/events`，类型为 `group_owner_transferred` 和 `group_dissolved`。远程通知用正文识别群，省略仅适用于本服群号的链接。同一删除或继任记录在通知、清除与游标提交后重复返回时只应用一次。
- 接收删除后，注销用户对应的跨服私聊从 `/direct/sessions` 消失，`/direct/history` 返回 `404 federation_peer_deleted`，对应发送或排队重试也返回该错误。客户端清除已打开私聊的消息和草稿。空会话仍返回 `404 not_found`。解散群从 `/groups/sessions` 消失，`/groups/cached-history`、实时群历史及媒体读取返回 404。相关草稿和已确认队列回执一并移除。离线期间只能看到本机此前有权读取且还未收到删除的副本，重新连通后自动收敛。设备已有文件的清理由设备侧消费者负责。

## 伙伴同步

`POST /federation/v1/chat/lifecycle` 使用既有 Ed25519 请求／响应封装及当前配对代际。查询正文为 `{"after_sequence":0}`，返回单页 `items[{sequence,event}]` 和 `has_more`。每页最多 32 项，严格按序号升序，有间隔的序号属于别的接收范围。接收服将最后一个成功应用的序号与清除、通知和防回写标记写入同一事务。临时下线、进程重启和同实例重配从该位置恢复。

- `account_deleted` 的范围是签名来源实例，仅携带注销账号的稳定本地用户 ID。现有直连伙伴可接收，以清除私聊和相应队列，并撤销该用户在伙伴归属群中的成员资格。群发言保留。
- `group_dissolved` 以签名来源为群归属实例。只有曾有成员或请求的伙伴接收，仅在解散时的现有成员需要通知的情况下附带其 ID 和群名。
- `group_owner_transferred` 仅发给群的现存远程成员所在实例，提供指定本地收件人和通知文本所需字段。实时成员列表提供完整群主引用。
- 同步跨服私聊及逐用户群缓存时，数据写入事务检查永久删除标记，旧回执或旧授权响应无法回写。配对关闭期间没有生命周期传输，换域使用同一密钥时沿用游标。业务库和实例身份库作为一组备份／恢复。此契约需要两端支持，单边升级期间未同步的记录等待兼容伙伴上线。

数据库版本为 21。可从阶段④的版本 18，或 DEA-538 单独候选的版本 15／16 升级。迁移保留历史并为已注销账号和跨服解散群建立初始记录。
