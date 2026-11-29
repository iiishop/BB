# 主动解除互联与同身份重新配对

管理端用本机 Cookie 和写入所需的 CSRF 头调用 `POST /admin/api/federation/peers/unpair`，请求及响应均为 `{instance_id}`。本机先持久停止互联，再向对端发送绑定本次配对的签名解除通知。对端不可达时，服务器保存待交付的解除通知，本机继续处于解除状态。解除接口可安全重复调用。解除期间双方已确认的私聊历史与本机此前获准保存的群历史仍可回读。

客户端从本机 BB Bearer 入口判断当前资格。

- 私聊用 `POST /chat/federation/peers/access` 获取 `paired`，为 false 时停用输入和重试。群用 `POST /chat/federation/groups/sessions` 中的 `send_access`，其中 `unpaired`、`checking`、`not_member` 阻止发送，`offline` 保留临时掉线排队能力。
- 处于解除状态时不接收新草稿。本地待发记录标记 `cancelled` 并清除正文。已发出且当时结果未知的请求可能已到达主服，解除不会撤回已提交消息。
- 通过原配对邀请和本机确认入口重新配对。签名接受回执与实例请求携带本次配对代际。已经退役的邀请、请求和队列不能匹配新代际。历史仅由先前可信的实例指纹及本地用户和群引用索引，同域换钥没有继承。
- 重配后，群历史先从群主服核对成员和可读范围。仍在群的用户可补齐中断期间获准的消息；被踢或退群的用户被拒绝，并清空该用户原授权缓存。校验成功后才把会话标为 `available`。尚未核对时，缓存接口返回 `409 membership_verification_required`。
- `GET /admin/api/federation/queue-counts` 使用同一管理 Cookie。返回目前每个活跃伙伴的 `queued_count`，包含本机当前配对代际中 `pending`、`sending` 和 `uncertain` 的业务发送。此数不包含已提交或已解除代际的消息。

当前已验证地址和密钥的读取仍使用原管理入口。业务发送、群历史、收件箱及目录在本机或对端确认解除后停止跨服传输。回环网络验证不依赖公网 Tunnel。
