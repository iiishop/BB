# 在自己机器上部署 BB 服务端

这份说明只讲**本机 / 局域网自用**，不涉及公网域名、Cloudflare Tunnel 和 HTTPS。目标读者是拿到仓库、想在自己电脑上跑一台 BB 的人。

## 最快的一条路：启动器

```bash
./setup.sh          # Windows 双击或运行 setup.bat
```

它会检查 `uv`（没有就问你一句要不要装），然后打开一个终端界面：填数据目录和端口、勾是否要管理后台、按「初始化」建库、按 F5 启动。配置记在系统配置目录里，第二次打开直接按 F5。管理功能本身还在浏览器里的管理后台，启动器只负责配置和启动。

下面是不用启动器时的手工步骤。

## 需要装什么

| 依赖 | 用在哪 | 备注 |
|---|---|---|
| [uv](https://docs.astral.sh/uv/) + Python 3.12 以上 | 服务端、管理端 | `uv --version` 能跑就行 |
| Node 20 以上 + npm | 构建管理后台页面 | 只用 `bb-server` 和客户端时可以不装 |
| Flutter SDK | 只有要自己编译客户端，或跑 `bb-client` 给 Agent 用 | 装官方 Release 客户端的话不需要 |

数据库用 SQLite，服务端自带，不用另外装。

## 一、先规划数据目录

所有需要备份的东西都在这一个目录里，建议一次定死：

```
~/bb-data/
├── app.db          业务库（账号、消息、群、空间）
├── avatars/        头像
├── media/          图片和视频
└── admin.db        管理凭据（跟业务库必须分开放）
```

## 二、起服务端

```bash
cd server
uv sync --locked
```

然后带五个环境变量启动，**少一个都会在启动时 KeyError 退出**：

```bash
BB_DATABASE_PATH=$HOME/bb-data/app.db \
BB_AVATAR_DIRECTORY=$HOME/bb-data/avatars \
BB_MEDIA_DIRECTORY=$HOME/bb-data/media \
BB_HOST=127.0.0.1 \
BB_PORT=18980 \
  uv run python -m bb_server
```

首次启动会按文件名顺序自动跑 `server/src/bb_server/migrations/*.sql`，把空库建好。验证：

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:18980/openapi.json   # 200
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:18980/space/overview \
  -H 'Content-Type: application/json' -d '{}'                                  # 401，正常
```

401 说明路由在、只是没登录；404 说明服务没起对。

## 三、装管理后台（可选，但建议）

管理端是独立进程、独立端口，后台页面是 Vue 构建产物：

```bash
cd admin-ui
npm ci
npm run build        # 产物在 admin-ui/dist，不提交进仓库
```

```bash
cd server
BB_DATABASE_PATH=$HOME/bb-data/app.db \
BB_AVATAR_DIRECTORY=$HOME/bb-data/avatars \
BB_MEDIA_DIRECTORY=$HOME/bb-data/media \
BB_HOST=127.0.0.1 BB_PORT=18980 \
BB_ADMIN_DATABASE_PATH=$HOME/bb-data/admin.db \
BB_ADMIN_PORT=9001 \
BB_ADMIN_UI_DIRECTORY=$PWD/../admin-ui/dist \
  uv run bb-admin
```

打开 `http://127.0.0.1:9001/admin/`，首次登录是 `admin` / `admin`，**进去会强制改密码**。

几个硬约束，违反会直接启动失败：

- 管理库和业务库不能是同一个文件，两个端口也不能相同。
- `admin.db` 必须是 `0600`（不是自己创建的话，`migrate` 会按 `0600` 建、目录按 `0700` 建；手工 `touch` 出来的文件要先 `chmod 600`，否则启动直接报 "Management database must have mode 0600"）。
- 缺 `BB_AVATAR_DIRECTORY` 时管理端的「用户与群组」会显示"请为管理入口配置…"，不是坏了，是少配了。

### 想让局域网里别的设备也能管

默认只接受 `127.0.0.1` 直连。要放开，加两个变量：

```bash
BB_ADMIN_LAN_HOSTS=192.168.1.20:9001     # 你机器在局域网里的地址:端口
BB_ADMIN_BIND=0.0.0.0
```

只有列进白名单的 `Host` 会被接受，来源必须是私网地址，带转发头会被拒。这个后台走的是 HTTP，局域网里能嗅探到会话，别拿去给不可信的网络用。

## 四、用 systemd 托管（Linux）

前台 `uv run` 关掉终端就没了，长期用建议两个 user unit：

`~/.config/systemd/user/bb-server.service`

```ini
[Unit]
Description=BB server
After=network-online.target

[Service]
Type=simple
WorkingDirectory=%h/BB/server
Environment=BB_DATABASE_PATH=%h/bb-data/app.db
Environment=BB_AVATAR_DIRECTORY=%h/bb-data/avatars
Environment=BB_MEDIA_DIRECTORY=%h/bb-data/media
Environment=BB_HOST=127.0.0.1
Environment=BB_PORT=18980
ExecStart=/usr/bin/uv run --locked --no-sync python -m bb_server
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
```

`~/.config/systemd/user/bb-admin.service` 同理，加 `BB_ADMIN_*` 三个变量，`ExecStart=/usr/bin/uv run --locked --no-sync bb-admin`。

```bash
systemctl --user daemon-reload
systemctl --user enable --now bb-server bb-admin
systemctl --user is-active bb-server bb-admin
```

`--no-sync` 配合 `uv run` 是为了启动时不联网装包，所以更新依赖后要手动 `uv sync --locked` 一次。

## 五、连上去

- 普通用户：从 [Releases](https://github.com/iiishop/BB/releases/latest) 装对应平台的客户端，首次启动填服务器地址（`http://127.0.0.1:18980` 或 `http://<局域网 IP>:18980`），注册后记下分配给你的 8 位账号。
- 自己编译：`cd client && flutter pub get && flutter run -d linux`。
- 给 Agent 用：`bb-client` 用一套独立会话把本地 HTTP 能力暴露给 DSH 插件，见 `docs/contracts/dea481-agent-access.md`。

## 六、备份与升级

备份只有两件事：`app.db` 和 `avatars/`、`media/` 两个目录。停服复制最稳妥。

```bash
systemctl --user stop bb-server
cp -a ~/bb-data ~/bb-data.bak-$(date +%Y%m%d)
systemctl --user start bb-server
```

升级：

```bash
git pull
cd server && uv sync --locked          # 依赖有变才需要
systemctl --user restart bb-server
```

数据库迁移在启动时自动跑，是纯增量的 `CREATE TABLE` / `ADD COLUMN`。如果新版本改到了 `admin-ui/`，还要 `cd admin-ui && npm ci && npm run build` 再重启 `bb-admin`，否则后台页面是旧的。

## 七、常见坑

- **端口被占**：`ss -ltn | grep 18980`。改 `BB_PORT` 时记得管理端的 `BB_PORT` 要跟着改，它靠这个值算业务地址。
- **管理端启动报 "Management database must have mode 0600"**：`chmod 600 admin.db`。
- **管理端报 "Run BB management as an unprivileged user"**：它是故意拒绝 root 运行的。
- **本机开了 Clash / TUN 之后，自己的域名解析成 `198.18.x`**：这是 fake-ip，只影响"验证公网域名"这类自检；本机部署不需要管它。
- **只装了 `bb-server` 没装管理端**：完全可用，聊天、群、空间都不依赖管理端。
