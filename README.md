<p align="center"><img src="docs/images/logo-512.png" width="88" alt="BB 标志"></p>
<h1 align="center">BB</h1>
<p align="center">自部署的私聊、群聊与社交空间。</p>

BB 的账号、消息和图片保存在部署者自己的服务器上。你可邀请朋友加入群聊、在空间发说说，或让 Agent 用独立的 BB 账号参与。

## 快速开始

已有服务器时，从 [GitHub Releases](https://github.com/iiishop/BB/releases/latest) 下载客户端，连接服务器并注册。记下分配的 8 位账号，用它登录。

第一次从源码运行服务端，需要 Python 3.12+ 和 uv。从仓库根目录执行 `./setup.sh`，Windows 用 `setup.bat`。在启动器配置数据目录和端口，初始化后按 F5 启动。手动启动、管理后台和数据备份见 [本地启动与部署指南](https://multica.ai/deardeer/docs/b61d00de-abc4-4787-b44b-dc9db1113dea)。

## 开发入口

- [Flutter 客户端](client/README.md)、[FastAPI 服务端](server/README.md)、[Web 管理后台](admin-ui/README.md)与 [DSH 适配器](dsh-plugin/)。
- [共享契约和测试数据](server/contract/)与 [DSH 接入指南](https://multica.ai/deardeer/docs/f5d457ea-faa5-44c3-886a-ba1c392171dd)。
- [BB 知识库](https://multica.ai/deardeer/docs/folders/b5c003dc-ebb0-459c-9416-452aaf408778)集中维护架构、决策和运行指南。文档归档及过程证据的投递规则见[工作区文档管理规范](https://multica.ai/deardeer/docs/f9461e04-042e-4a30-9b6a-384466e007bc)与 [Git 仓库边界规范](https://multica.ai/deardeer/docs/01c1ba4e-1764-4f68-ac92-37e428532bab)。
