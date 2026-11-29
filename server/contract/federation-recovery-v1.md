# 跨服断线恢复与会话回读

客户端使用本机 BB Bearer 会话。路径前缀为 `/chat/federation`。

- `POST /outbox/enqueue` 接收 `{kind,message}`。其中 `kind` 为 `group` 或 `direct`，`message` 分别使用原 `/groups/send` 或 `/direct/send` 请求体。202 表示本机已持久排队。客户端保留原 `client_nonce` 重试同一请求。
- `POST /outbox/list` 用 `after_sequence`、`limit` 按本机登录用户分页。指定页上的记录可能变更状态，读取状态请保留页首游标。队列响应的 `target` 是完整引用。私聊携带 `{instance_id,user_id}`，群聊携带 `{instance_id,group_id}`。用 `kind` 和完整引用选择当前会话，再按任务 `id` 区分条目。`client_nonce` 可在不同会话重复。当前配对代际下的 `pending` 项返回 `draft`，其结构与原 `message` 相同，包含文本及群聊回复与提及。其他状态或已失效代际的 `draft` 为 `null`。
- `POST /outbox/cancel` 接收 `{id}`，仅可取消当前登录用户的 `pending` 操作。他人任务返回 404；同一任务重复取消返回 `cancelled`。收到 `sending` 或 `uncertain` 时，服务端将以同一 nonce 核对未知结果。只有 `confirmed` 含服务端提交结果，其中群消息位置由群主服分配。已取消、失败或确认后，本机队列释放草稿。
- `POST /groups/sessions` 用 `after_group`、`limit` 读取该用户访问过并保存授权的远端群，返回 `next_after_group`、完整群引用、上次授权、缓存最高位置和 `send_access`。群名在群主服补收时取得，初次取得前可为空。返回中的 `available` 表示最近一次授权确认成功。发送仍由群主服以当前权限裁决。
- `POST /groups/cached-history` 接收原群历史请求体，仅返回本机该用户之前获准保存的记录。支持相同的前后位置翻页。跨进程重开可先检查会话列表，然后读取本地历史，随后更新群主服历史。
- `POST /peers/access` 接收 `{instance_id}`，返回当前是否配对。适合判断私聊输入能否继续使用。网络临时不可达仍属于已配对。

服务器按本机用户和群确认分页补收游标。阶段③的任意历史页可能已缓存，恢复从上次逐页确认的位置开始，用消息位置幂等写入。在某位用户被踢或退群，或者群主服确认其可读区间版本变更后，服务器清理该用户原区间的缓存。补收只写逐用户历史缓存与补收位置，无对外已读动作。

状态与权限详见 [跨服聊天契约](federation-chat-v1.md) 及 [业务 OpenAPI](../openapi.json)。
