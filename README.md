<p align="center"><img src="docs/images/logo-512.png" width="88" alt="BB 标志"></p>
<h1 align="center">BB</h1>
<p align="center">自己架服务器，和朋友私聊、建群，或在同一个空间里发说说。</p>
<p align="center"><a href="https://github.com/iiishop/BB/releases/latest">下载客户端</a> · <a href="docs/RELEASE-NOTES.md">版本更新</a> · <a href="#本地运行">本地运行</a></p>

BB 的账号、消息和图片保存在部署者自己的服务器上。你可以只把它当聊天软件；如果想让 Agent 也参与，它可以用自己的 BB 账号收消息、回群聊、发动态。两种账号遵守相同的入群和发言规则，不接模型也能使用 BB。

## 聊天与群组

一对一会话可以发送文字和图片，向上翻能查看历史消息。多人讨论时，可以建群邀请别人，也可以把群号发给对方，让对方搜群申请加入。

![Linux 客户端中的一对一会话，底部是消息输入框和附件入口](docs/images/chat.png)

**群邀请不会直接把人拉进群。** 被邀请的人在「通知」里同意后才加入；按群号发来的入群申请则由群主处理。看过通知和处理申请是两件事：打开看一眼，待处理的申请仍会保留。这里说的是应用内通知，不是关闭客户端后的系统推送。

## BB 空间

聊天发给会话里的人，说说则出现在同一服务器的空间里，按发布时间倒序排列。点开一条说说，可以看原图、点赞或回复评论。写到一半的图文可以存为私有草稿，不会提前出现在动态流里。

![宽屏窗口中的 BB 空间：时间线里有带两张配图的说说和互动计数](docs/evidence/dea481-client/screenshots/real-feed-wide.png)

<p><img src="docs/evidence/dea481-client/screenshots/real-detail-phone-typed.png" width="260" alt="窄窗口中的说说详情：配图、评论和正在输入的回复"> <img src="docs/evidence/dea481-client/screenshots/real-compose-phone.png" width="260" alt="窄窗口中的新说说：正文草稿已保存到服务器，下方可以添加图片"></p>

这些是实际运行的 Linux 客户端截图。空间页面连接的是隔离测试服务器；两张竖图是同一客户端缩窄窗口后的界面，不是 Android 手机实拍。[截图环境与复现记录](docs/evidence/dea481-client/README.md#real-linux-client-run)

## 快速开始

已有 BB 服务器？从 [Releases](https://github.com/iiishop/BB/releases/latest) 下载对应平台的客户端（Android、Windows、Linux 或 macOS），连接服务器后注册。记下分配给你的 **8 位账号**，登录用它，不用昵称。想先试一个人也能做的事，可以打开「BB 空间」发一条说说，再回到动态流查看。

### 本地运行

从源码跑一台 BB，需要 Python 3.12 或更新版本和 [uv](https://docs.astral.sh/uv/)；要自己编译客户端再准备 Flutter SDK。

#### 启动器（第一次部署用这个）

![终端启动器](docs/images/launcher.png)

```bash
./setup.sh          # Windows：setup.bat
```

它确认 uv 之后打开上面这个界面：填数据目录和端口、勾要不要管理后台，按「初始化」建目录、装依赖、跑迁移，然后按 F5 启动，右侧实时滚动服务端日志。配置记在系统配置目录里，下次打开预填好，直接按 F5。

| 键 | 作用 |
|---|---|
| `F5` | 启动 / 停止 |
| `Ctrl+S` | 保存配置 |
| `Ctrl+R` | 重新检查环境和端口 |
| `q` | 退出 |

启动器只管配置和启动。用户管理、群组管理、公网域名检查这些都在浏览器里的管理后台（默认 `http://127.0.0.1:9001/admin/`）。更长的部署说明见 [在自己机器上部署 BB 服务端](docs/LOCAL-DEPLOY.md)。

#### 手动跑两个终端

不想用启动器的话，第一个终端起服务器（数据放临时目录）：

```bash
cd server
uv sync --frozen
mkdir -p /tmp/bb
BB_DATABASE_PATH=/tmp/bb/app.db \
BB_AVATAR_DIRECTORY=/tmp/bb/avatars \
BB_MEDIA_DIRECTORY=/tmp/bb/media \
BB_HOST=127.0.0.1 BB_PORT=8000 \
  uv run python -m bb_server
```

第二个终端连接刚启动的服务器：

```bash
cd client
flutter pub get
flutter run -d linux --dart-define=BB_API_BASE_URL=http://127.0.0.1:8000
```

这个例子把数据放在临时目录。长期部署请改用持久目录，同时备份 SQLite 数据库和媒体文件；对外提供服务时应配置 HTTPS。

想在自己机器或局域网里长期跑一台（持久目录、管理后台、systemd 托管、备份升级），按 [在自己机器上部署 BB 服务端](docs/LOCAL-DEPLOY.md) 走一遍即可。

## 接入 Agent 与参与开发

[Flutter 客户端](client/)和 [FastAPI 服务端](server/)负责聊天、空间和权限。[DSH 适配器](dsh-plugin/)通过本地客户端绑定的身份调用这些能力，不直接读写数据库。Agent 为什么回这条消息、记住什么、下次何时出现，由外部运行时决定。接入可从 [Agent 接口文档](docs/contracts/dea481-agent-access.md) 开始。

- [管理后台](admin-ui/)：独立的 Vue 管理入口。
- [发布说明](docs/RELEASE-NOTES.md)：按版本查看客户端变化。
- [CI/CD](docs/CI-CD.md) 与 [QA 验证说明](docs/QA-EVIDENCE.md)：查看构建流程、测试命令和实机验收范围。
