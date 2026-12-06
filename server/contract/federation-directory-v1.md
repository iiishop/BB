# 实例目录与跨服入群请求 v1

DEA-541 rev0 阶段②。客户端使用本机业务端口及原 BB Bearer 会话。完整请求、响应和错误信封见 [业务 OpenAPI](../openapi.json) 和 [共享 DTO](src/bb_auth_contract/federation_directory.py)。

## 归属引用

用户引用 `{instance_id, user_id}` 使用分配给本地用户且不会随昵称、BB 号复用而转移的标识。公开 `account` 是 8 位 BB 号。群引用 `{instance_id, group_id}` 使用群所属服已有的 `group:…` 会话 ID。群号用于查找。域名在 `origin` 中展示，仅作入口地址，未绑定的本服可返回 `null`。客户端用完整引用比较对象及构造变更请求。请求 ID 由群主服生成，和群引用一起定位待处理记录。

业务库迁移 15 为历史账号回填用户标识，由数据库在账号创建时分配以后使用的标识。现有登录、BB 号、会话 ID、群资料和单服入口沿用原契约。

## 客户端入口

以下均为 JSON POST，以 `/chat/federation` 开头。应用可从搜索或收件箱返回的 `local_instance_id` 识别同服操作。

| 后缀 | 请求 | 结果 |
| --- | --- | --- |
| `/users/search` | `query`，可选 `limit`、`instance_id`、`after_account` | 搜索本服和直接配对服，匹配完整 BB 号或昵称的字面子串，昵称忽略大小写。同号用户分属各自来源。每源独立分页，继续时传原查询、来源及 `next_after_account`。每源默认最多 15 条。 |
| `/groups/search` | `group_number`，恰好 8 位且首位非零 | `unique` 返回完整 `profile`，可直接打开资料。 `multiple` 返回带引用、群名、群号、域名与头像版本的 `matches`。 `none` 表示所有已查来源均无匹配。若任一直连来源无法验证，返回 `incomplete` 和可用的候选，并列出 `unavailable`。 |
| `/groups/profile` | `group` | 读取选定群的公开资料，按完整引用定位。 |
| `/groups/avatar` | `group` | 返回 JPEG 缩略图的 Base64 和头像版本，图像从选定群的主服读取。 |
| `/groups/invite` | `group`、`user` | 在群所属服向直接伙伴的具体用户签发待处理邀请。复用现有群主与成员邀请权限。 |
| `/groups/apply` | `group` | 从登录用户的本机向选中群的直连主服提交申请。申请人由本机登录身份决定。 |
| `/groups/inbox` | 可选 `instance_id`、`limit`、`before_request_id` | 本地页返回本人作为现任群主收到的跨服申请。伙伴页返回伙伴群主服发给本人的定向邀请。下一页使用对应来源和 `next_before_request_id`。失联的来源出现在 `unavailable`。 |

从多个群命中中选定群后，可先调用 `/groups/profile`，再提交申请。使用 `/groups/avatar` 时向本机带原会话即可，业务服务负责验证和读取对方头像。客户端根据群或用户同属于本服时沿用 `/chat/groups/invite`、`/chat/groups/apply` 和 `/chat/notices/*`，跨服入口拒绝混用。

跨服申请和邀请由群所属服事务性提交。相同类型、群引用及目标用户在记录待处理期间重试返回同一条记录。发出申请后若回执超时，可重发同一群引用。收件箱读取待处理记录，邀请由目标所在服实时读取群主服，失联时返回来源不可用。处理决定与入群后读写见 [跨服聊天与群主服授权](federation-chat-v1.md)。失联补同步属阶段④。

## 直连实例协议

`/federation/v1/directory/*` 由 BB 实例调用。发送前验证目标域名的 HTTPS 与当前公钥，接收端按已配对实例的公钥验证用途、发件方、收件方和有效期。签名响应绑定原请求摘要。实例端搜索只查询自己的库，账号与群的注册、密码和会话留在各自服务器。

`POST /user-profile` 与 `POST /user-cover` 接收 `viewer` 和 `user` 的完整用户引用。发起服从已认证的 BB 会话确定 `viewer`，资料所属服校验查看者由签名发起服背书、配对代际有效、未收到该查看者的注销记录且目标属于本服。个性签名与封面沿用普通登录用户可读的现存账号资料规则。目标不存在或已注销时返回签名的空结果。

资料回复包含目标引用、BB 号、昵称和当前签名。封面回复包含目标引用、MIME、显示图版本、缺省标记和标准 Base64 显示图，解码上限 512 KiB。客户端通过应用 GET 读取原有响应形状，同行连接不传递用户的 Bearer token。封面原图和账号会话仍留在所属服。

应用协商入口 `GET /chat/app/capabilities` 宣告可用扩展。支持 `directory_refs` 时，可从 `POST /chat/app/directory/resolve-number` 按 `kind` 和完整八位 `number` 查本服及所有直接伙伴的 exact match。结果同时报告 `multiple` 和 `incomplete`。超时保留当前配对代际的已知候选并标为 `stale`，陈旧候选不带可操作的会话地址。目录不完整时，新号码操作须等待完整结果或由调用方给出明确 Ref。未设置域名的来源使用「未命名 <短实例标识>」。用户和群分桶，号码不用作资源主键。

`POST /chat/app/directory/resolve-ref` 将明确 Ref 映射为既有应用地址。会话、联系人、搜索和群成员投影 opt-in 后包含对应 Ref。Dart 回环服务继续承担 `/v2/`、消费者身份和消费键；业务服务保留 BB Bearer 鉴权。

`GET /chat/app/users/{user_id}/profile|avatar|cover` 先验证目标和来源授权，再评估 ETag。跨服头像经 `directory/user-avatar` 返回所选图片变体。签名的 `directory/profile-changes` 按本源扫描游标返回资料修改和注销提示，不携带资料正文或图片。
