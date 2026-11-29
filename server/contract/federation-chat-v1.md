# 跨服聊天与群主服授权 v1

DEA-541 rev1 阶段③。客户端使用本机的 BB Bearer 会话，新增接口均为 JSON POST，前缀为 `/chat/federation`。[业务 OpenAPI](../openapi.json) · [共享 DTO](src/bb_auth_contract/federation_chat.py) · [查找用户、群及待办](federation-directory-v1.md)

客户端在所有请求中使用完整引用。用户为 `{instance_id,user_id}`，群为 `{instance_id,group_id}`，BB 号和群号用于展示或查找。服务端从本机登录身份取得请求者，群主服按用户授权。群内看到的其他实例成员只授予该群内的操作对象身份，搜索与私聊仍需要直接配对。

## 申请、邀请与群

| 后缀 | 请求 | 结果与权限 |
| --- | --- | --- |
| `/groups/decide` | `group`、`request_id`、`accept` | 群主在主服处理申请，受邀账号在自己的服处理邀请。返回原请求和 `accepted` 或 `rejected`。重放同一决定返回同一结果。有新成员资格时，群主服在同一事务中结算请求并保存读区间。 |
| `/groups/send` | `group`、`client_nonce`、`text`、可选 `reply_to` 和 `mentions` | 发送文本。回复使用同群且发送者可读的消息 ID。提及传当前群成员的完整用户引用。成功响应携带群主服确认的位置。 |
| `/groups/history` | `group`、可选 `limit` 以及 `after_position` 或 `before_position` | 返回当前用户的授权 `grant`、按位置升序的 `items`、`next_position` 和 `has_more`。两个边界互斥，未传时从当前有权读的首条开始。向前、向后翻页均使用相应边界和 `next_position`。 |
| `/groups/members` | `group`、可选 `after_user` 和 `limit` | 当前成员可读取群成员及其归属。按用户引用顺序分页，下一页传 `next_user`。 |
| `/groups/remove` | `group`、`user` | 群主在群主服移除该群的外服成员，返回撤销后的 `grant`。 |
| `/groups/leave` | `group` | 外服成员退出选定群，返回撤销后的 `grant`。 |

申请与邀请继续从原阶段②入口提交和读取。收件箱只返回待处理记录。成功入群后，以 `/groups/history` 返回的 `grant` 为准。已有单服成员使用原有邀请、申请和成员管理入口。主服上的成员可通过新历史入口读取包含跨服发言的统一时间线。

`grant.visible_after` 是该用户本轮获准加入时的主服已提交位置，当前可读范围严格大于该值。离开或被移除停止群读写。再次加入获得新版本和新起点。读取消息时，早于当前用户可读起点的回复引用会隐藏。群主服给本服既有消息和跨服消息分配同一组位置。其他参与服只在其用户拉取时保存该用户获准读取的结果，按用户、群和位置隔离。确认授权被撤销或看到新版本后，旧缓存按该用户清理，已验证为过期的响应不能恢复缓存。

## 直连私聊

| 后缀 | 请求 | 结果 |
| --- | --- | --- |
| `/direct/send` | `peer`、`client_nonce`、`text` | 与直接配对服的已存在用户发送文本。成功时双方都有授权会话和持久消息，返回消息稳定 ID 和双方一致的 `position`。 |
| `/direct/history` | `peer`、可选 `before_position`、`limit` | 读取本机该用户已确认的私聊副本。默认最近一页，页内升序，旧页使用 `next_before_position`。 |
| `/direct/sessions` | 可选 `after_conversation_id`、`limit` | 枚举本机登录用户已经有确认消息的直连会话。下一页使用 `next_after_conversation_id`。 |

同一用户对按完整引用生成会话 ID。两实例指纹的字典序中较小者负责分配位置。它在本机发送时先提交待确认记录，收到另一端的签名落库回执后才向客户端报告成功。另一端发送时先由该权威服提交并返回签名结果，再由发送服落库。失败或回执丢失时可用原内容和原 `client_nonce` 重试，nonce 以发送者和会话为范围。群发送同样用原 nonce 重试，由主服去重。阶段④接入自动补漏、排队和媒体。

文本新发送上限为 1,600 字符。群历史包含已有单服文本和系统消息，已有图片或附件在跨服投影中显示占位，字节传输属后续阶段。对外已读保持原有边界。

## 实例协议与迁移

`/federation/v1/chat/*` 复用直接配对实例的 Ed25519 请求信封及绑定原请求摘要的签名结果。目标群一律由所属实例处理，其余实例仅发起本机用户请求。成功、明确拒绝和网络未知结果保持不同结果。迁移 16 保留阶段②的待处理请求 ID 和归属，引入群主服成员、历史、逐用户缓存，以及本机私聊会话和消息副本。
