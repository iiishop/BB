# BB FastAPI 服务端

Python 3.12+，使用 uv 和 SQLite。保留同仓的 `server/contract/`，用于服务端与 DSH 插件共用的 DTO、校验和测试用例。

在仓库根目录运行服务端回归：

```bash
uv run --project server --locked pytest server/tests
```

业务监听和管理后台分别用 `bb-server` 与 `bb-admin` 启动。环境变量、管理页构建与数据备份见 [BB 本地启动、自托管与备份恢复](https://multica.ai/deardeer/docs/b61d00de-abc4-4787-b44b-dc9db1113dea)。

- [业务 OpenAPI](openapi.json)及[管理 OpenAPI](contract/admin-openapi.json)。
- [服务端、账户资料与本机管理契约](https://multica.ai/deardeer/docs/daf73352-19cd-45e8-b8c9-9e6ab3ceb511)及[实例互联](contract/federation-v1.md)。
