# DEA-517 修订 1 · 群聊提及与 DEA-519 共用未读提醒

`src/bb_auth_contract/chat_alerts.py` 定义共用汇总、跳转及精确可视确认，
`src/bb_auth_contract/mentions.py` 定义群 @ 明细与发送工具请求。
本修订替代此前仅群 @ 的汇总及确认路径。

## 发送与候选

复用群成员页的账号、昵称、头像。编辑器在原光标处插入可读文字，独立跟踪选中的账号。
`POST /messages` 的群正文支持 `{type: "mention", account}`。目标账号须仍为本群有效成员，
否则整条发送返回 `422 validation_error`。服务器在发送事务内取与群成员列表相同的显示名，
将昵称里的换行替换为空格。普通正文在遇到图片前将连续文字和提及拼为一个文字 part。
Markdown 正文保留有序提及 part，见 [聊天 Markdown 契约](chat-markdown.md)。历史显示发送时
的名字与顺序，图片保留在原位置。消息与按账号去重的提醒一起提交，自我提及沿用现有免提醒规则。
同一 nonce 重试必须保留有序输入（包括账号与位置），提交成功的消息原样重放。

普通群正文的文字 part 可提交 `mentions: [{start, end, account}]`。范围是该
part 原文字的 UTF-16 半开区间，按位置递增且不重叠。服务端按选区与有序 `mention` part
共用账号校验和昵称快照，保留周围普通文字。两种逐处写法都不能与非空的旧
`mentioned_accounts: string[]` 同时提交。最多 100 个唯一提及账号。旧客户端的账号列表
仍用于提醒，已有消息和原 nonce 保留兼容。

## DEA-528 群消息读回

普通消息随图文正文保存可选的 `mention_spans`。每项的 `part_index` 是回执
`content` 中从零开始的文字 part 下标，`start` 和 `end` 是该段发送时正文中的 UTF-16
半开区间。下例前两处是同名账号，第三处是手打文字。表情占两个 UTF-16 单元。

```json
{
  "content": [{"type": "text", "text": "🙂 @小林 / @小林 / @小林"}],
  "mention_spans": [
    {"part_index": 0, "start": 3, "end": 6, "account": "10000002"},
    {"part_index": 0, "start": 9, "end": 12, "account": "10000003"}
  ]
}
```

发送回执、重试、操作查询、群历史、单条消息、上下文和提醒明细均可读回。旧消息和仅含
普通文字的正文省略该字段。Dart 从现有 `TextPart.mentions` 取每处绑定，历史显示取原正
文片段。

## Flutter/Dart 到服务端

以下均使用现有 Bearer 会话授权、JSON POST 和 HTTP 200 成功响应。对于指定会话请求，
无会话查看权限、群已解散或已退出群返回 `404 not_found`。

| 路径 | 请求 | 返回 |
| --- | --- | --- |
| `/chat/alerts/summary` | `{after_conversation_id?, limit?}` | `{items: [{conversation_id, display_name, unread_mention_count, unread_reply_count, latest_alert}], next_cursor}` |
| `/chat/alerts/list` | `{conversation_id, before_position?, limit?}` | `{items: [alert], next_cursor}` |
| `/chat/alerts/mark_seen` | `{conversation_id, message_ids}` | `{unread_mention_count, unread_reply_count}` |
| `/chat/mentions/list` | `{conversation_id, before_position?, limit?}` | `{items: [{message_id, position, sender_account, sender_username, created_at, content, mention_spans?}], next_cursor}` |

`alert` 为 `{message_id, position, mention, reply}`。同一条同时是回复和 @ 时，
两类计数各增一，跳转列表仍只有一条。此时一个按钮可使用回复文案。汇总昵称为群名或
私聊对方昵称。汇总只包含有未读提醒的会话，每会话一行，按会话 ID 升序，使用上一页
`next_cursor` 作为 `after_conversation_id`。明细按位置降序，使用 `next_cursor` 作为
独占的 `before_position`，`limit` 默认 50，范围 1–100，`null` 表示结束。
翻页读取实时集合。用户可通过既有 `GET /messages/{message_id}/context` 定位
未加载历史。群 @ 明细正文使用聊天有序图文 part。

客户端仅在聊天处于前台且消息实际进入可视区时提交精确 ID，可批量提交 1–100 个 ID。
同一 ID 可安全重试，清掉该条的两种提醒，其他消息继续保留。普通会话游标、打开群、
加载、预取、查询、定位失败均不影响提醒。常规群或消息事件、登录和回到前台时可刷新汇总。
退出及账号切换时丢弃对应显示状态。

## MCP

- 首项工具沿用 `list_unread_mention_groups`，范围扩展到群聊和私聊。请求沿用汇总分页，
  结果每会话仅有 ID、名称、两种未读数量，无正文或跳转元数据。
- `list_unread_mentions` 继续接受群会话 ID，返回该账号被明确提及的消息及分页。
- `send_group_mention` 接受 `conversation`（群引用）、`operation_id` 和有序的
  `content`。一次调用发送一个气泡，`content` 最多 100 个 part，至少有一项
  `mention`。把 `mention` 放在文字中需要显示的位置，账号可从 `list_group_members`
  取得。普通 `text` 内的 @ 不产生提醒。图片使用与 `send_message` 相同的
  `{type: "image", source: {...}}`，指定 `filename`、`mime_type` 及
  `base64`、`path`、`url` 三者之一。

```json
{
  "conversation": {"type": "group", "id": "group:0123456789abcdef0123456789abcdef"},
  "operation_id": "example-group-mention",
  "content": [
    {"type": "text", "text": "请 "},
    {"type": "mention", "account": "10000002"},
    {"type": "text", "text": " 看图，"},
    {"type": "mention", "account": "10000003"},
    {"type": "text", "text": " 回一下"}
  ]
}
```

若两个账号的显示名分别为小林和小陈，提交后气泡显示「请 @小林 看图，@小陈 回一下」。
旧 MCP 请求中的 `mentioned_accounts` 返回 `422 validation_error`。迁移时把正文里的可见
提及和账号列表合成上面的有序 part。对结果未知的旧请求，先用原 `operation_id` 调
`get_operation` 对账，再决定是否发送新请求。

Linux 隔离实测（先在 `client/` 执行 `flutter pub get`），在仓库根目录运行
`xvfb-run -a uv run --project dsh-plugin --locked python dsh-plugin/probes/group_mention_mcp.py`。
脚本用临时数据库、合成账号、独立 Dart、MCP stdio 与 Flutter 群聊页验证发送、提醒及重开。

本地路由为 `/v2/chat/<工具名>`，沿用 `expected_identity`、owner capability 及
identity/result 回执。两个查询工具没有读状态副作用。可视确认是 Flutter 客户端入口。

## DEA-519 服务端接入

新回复的发送事务在消息入库后、提交前调用
`bb_server.chat_alerts.record_reply(db, conversation_id, position, sender, original_author)`。
发送重放直接返回已有消息。提交失败会同时回滚提醒，已退出群的原作者不会获得提醒。共享表 `chat_unread_alerts` 以 `(account, conversation_id, position)`
作主键，`mention` 与 `reply` 分别表示两个未读类型。回复明细可按当前账号、
已授权会话和 `reply=1` 查该表，再按会话与位置关联回复消息。引用关联与全部直接回复列表
由 DEA-519 持久化和查询。


## Dart 接线

`SharedConversationService` 提供 `listAlertSummary`、`listConversationAlerts`、
`markConversationAlertsSeen` 和 `listGroupMentions`。调用方可传入捕获的 `AuthIdentity` 来约束
批量可视确认只在原账号下提交。群聊发送使用 `ChatService.sendBody` 或
`ChatService.sendComposed`，`targetAccount` 使用群会话 ID。编辑器把已点选范围交给
`OutgoingText.mentions`，MCP 继续用有序 `OutgoingMention`。失败重试保留原 operation ID
和原正文、选区及账号。
