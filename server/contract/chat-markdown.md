# DEA-531 rev 0 · Markdown 正文与发送准备

私聊和群聊继续使用既有正文消息、会话权限、回复 ID、媒体上传和操作 ID。
正文含 `body_format: "markdown"` 时使用本约定。服务端 JSON POST 与本地
`/v2/chat` 请求均接受这个可选字段。省略字段沿用现有正文解释及操作摘要，
已有历史无需重写。新版 Flutter 与 MCP 的正文发送默认填 `markdown`；
正文附件消息和系统消息沿用原模型。MCP 测试旧投递协议时可显式传
`body_format: null`，插件会向本地发送入口省略该字段。

## 有序正文

| 类型 | `POST /messages` 输入 | 历史、重放与上下文 |
| --- | --- | --- |
| 普通 Markdown 源码 | `{"type":"text","text":"**原文**"}` | 原样保留，含换行 |
| 有序群提及 | `{"type":"mention","account":"10000002"}` | `{"type":"mention","account":"10000002","text":"@发送时的昵称"}` |
| 既有 BB 图片 | `{"type":"image","media_id":"…"}` | 原样保留 |
| Markdown 外链图或 Mermaid 快照 | `{"type":"image","media_id":"…","markdown_source":"…"}` | 原样保留，图片始终从 BB 的授权媒体入口读取 |

正文仍为同一条有序 `content` 数组。最多 100 个 part，文字 part 和
`markdown_source` 各最多 20,000 个 Unicode 码点。普通图、外链快照和 Mermaid
快照在一个图片序列里。复制正文时按序拼接 `text`、提及的 `text` 以及图像的
`markdown_source`，沿用现有普通图的复制约定。快照 part 的源码只供整条复制，
渲染和查看大图均使用 `media_id`。单块复制代码仍使用该块源码。

客户端可用内部占位把相邻 text、mention 和 image part 放入同一 Markdown 文档，
保留跨 part 的段落与格式。只根据真实 part 绑定提及或 BB 媒体。未准备的 Markdown
图像语法留在 text 中时只能作为普通链接或源码显示，收件端不主动访问外部 URL。
HTML、代码、图表和公式均视为正文数据。Markdown 引文与 `reply_to_message_id`
是两种独立表示。

提及输入沿用 DEA-527 PR #129 的 `{type:"mention",account}`。发送方仅在正文中
插入绑定群成员的 part，代码内的 @ 保留为文字。服务端在同一事务验证有效成员、
固定带 @ 的当前昵称、按账号去重记录提醒。不能同时传行内提及与非空
`mentioned_accounts`。旧的 `mentioned_accounts` 仍用于旧格式发送。
列表及回复摘要使用可读文字，图片用既有图片摘要。只在 Markdown 模式解释 Markdown。

## 本地发送路径

Flutter 草稿及三个 MCP 正文工具（`send_message`、`send_reply`、
`send_group_mention`）共享本地发送准备。请求携带同一个 `operation_id`，
本地发送层用现有身份绑定和操作账本；已有提交返回相同回执。
本地 `content` 的手动图片仍使用 `{type:"image",source:{filename,mime_type,base64|path|url}}`。
文字 part 可直接带 Markdown 源码。语法解析识别真实图节点与 Mermaid 围栏，忽略代码、
转义及字面 @。解析、图片准备及上传均在调用既有 `POST /messages` 前进行。Markdown
自动抓取只处理 HTTP(S) 图片，请求不携带 BB 会话凭据。
任何图片仍在准备且未超时，零条投递。发送层可异步准备图片，最终按 part 原顺序提交一次。

已在发送方准备字节的图片可在本地请求的 image part 加 `markdown_source` 和
`timeout_fallback`。这两个字段只用于 Markdown 正文，后者是该 part 上传超时后
原位使用的文字。外链图片快照保留原图语法作为 `markdown_source`；下载或上传超时
原位使用 `[说明](原URL)`，空说明用原 URL。序列化合法 Markdown 链接时转义需要
转义的字符。其它成功图片保留。手动普通附件没有原 URL 时沿用原错误行为。

Mermaid 在本地用受限渲染器生成 PNG；一张成功快照的 `markdown_source` 包含原
围栏及源码。语法错误保留整段围栏作为 text，继续准备其它图片。渲染或上传超时
无外部原 URL，保留源码文本。渲染器不访问网络、不读调用者文件、不运行正文脚本。
上传的输出仍接受既有 BB 图片校验和限制。准备未完成时没有消息事件或提醒。

操作账本须在第一次提交前固定每项已上传的媒体引用或已选的文字降级。
入库 nonce 包含正文格式及最终有序内容。相同请求重放原消息，不同请求冲突。
若消息提交回执结果未知，用原 operation ID 查询；已尝试投递的请求保持同一
有效载荷，不能把消息提交超时视为媒体超时重新发送。服务端案例复用现有附件权限、
消息/提醒原子提交和会话访问检查。
