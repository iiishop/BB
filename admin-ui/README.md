# BB 管理后台（Vue）

DEA-469 阶段 C 的 `admin-ui/`。消费现行管理机器契约
[`server/contract/admin-openapi.json`](../server/contract/admin-openapi.json)
和 [本机管理契约](https://multica.ai/deardeer/docs/daf73352-19cd-45e8-b8c9-9e6ab3ceb511)，
不另造身份、任务或 wire 定义。

- 构建产物：`dist/`（不提交），资源 base `/admin/`，API 相对 `/admin/api`。
- 由独立的 `bb-admin` 管理 origin 同源提供；业务监听不挂载管理页。
- 包含 Home、配置、本站用户与群组、登录和改密。Home 显示本机可见网卡的近期收发速率和业务数据库所在卷的已用、可用空间，进入页面时读取，也可手动刷新。

## 开发与校验

```bash
npm ci
npm run build        # 生产构建到 dist/
npm run typecheck    # vue-tsc --noEmit
npm test             # Vitest 单元/组件/契约测试
npm run test:e2e     # Playwright + 真实 bb-admin（见下）
npm run test:e2e:profiles  # 真实 bb-admin、bb-server 和隔离资料库，需先构建
```

`npm test` 中包含一个规范 DTO 回归：优先使用 `server/.venv` 的 Python，否则执行
`uv run --project ../server --locked python`。CI 需安装 uv（或用
`ADMIN_UI_PYTHON` 指向带 pydantic 的解释器）。

`npm run verify` 依次执行 typecheck、test、build。CI 由 Forge 从仓库根接线；
本目录不修改共享 CI。

## Corner Cafe 样式

共享控件使用 `src/style.css` 中的暖纸、墨线与语义色，配合 `index.html` 中只作用于
装饰描边的 SVG 滤镜。桌面外壳使用深色导航栏与暖纸顶栏；已有表单、状态胶囊、
凭据弹窗和计划确认复用这些样式；
不加载外部字体或演示资源，不改变原有路由和操作契约。

## 数据与安全约定

- 管理会话是 `HttpOnly` Cookie；CSRF 只保存在内存，刷新时重新 `GET /admin/api/session`。
  不使用 `localStorage`/`sessionStorage`/`document.cookie`（`tests/static-guards.test.ts` 防回归）。
- 所有变更请求使用 `credentials: 'same-origin'`、`X-BB-Admin: 1` 和内存中的
  `X-CSRF-Token`；没有 CORS 或 Origin 覆盖。服务端仍负责 Host/Origin/CSRF 校验。
- 页面不依赖内联脚本/样式或外部 CDN，兼容服务端 `default-src 'self'` CSP。
- 管理 API Token 是 write-only：仅作为提交参数进入内存，不回显、不落浏览器存储；
  刷新恢复使用 `GET /admin/api/tasks/current` 的 task_id，再向
  `POST /admin/api/tasks/{task_id}/authorization` 补交凭据（B/C 交接增量）。
- Vue 不持有任务真相：只展示服务端快照；断线不重建任务。双击由提交中守卫 +
  计划级幂等键约束；刷新从 `tasks/current` 恢复并从快照 `seq` 重新订阅 SSE。
- 任务接收统一按“权威快照 epoch + 最新读取序列 + stream 所有权”裁决：延迟返回的
  `/tasks/current`、并发读取和已替换 EventSource 的迟到回调都不能覆盖新任务或
  关闭其事件流；不按单个 task_id 特判。
- 所有登录态异步响应绑定 session epoch：logout/会话失效后，迟到的 current、config、
  save 与 authorize/probe/execute 响应不能写状态、显示保存成功或创建 SSE。
- 共享 `busy`/`restoring` 也有所有者 token；旧操作的成功/错误/`finally` 均不能清掉
  新会话或新操作的 busy/restoring。logout 的迟到 `finally` 不清除新会话。
- mutation 响应只在其目标 task 仍是当前任务时被采纳；旧 authorize/probe/execute
  响应不能重新夺取任务归属。配置快照按单调 `version` 接收，GET/PUT 落后版本不回滚
  草稿、保存提示或后续计划。
- 胶囊标题只在 `instance` 检查实际 passed 时显示“公网验证通过”；安装完成或
  只读检查完成不冒充公网验证。
- 域名草稿与已保存配置分离：草稿未保存时禁止探测/生成计划，计划/执行使用
  已保存版本；保存新域名后旧探测任务必须重新探测才能再计划。
- `PlanExecute.idempotency_key` 必须是 UUID：界面为每个 `plan_id` 在页面会话内
  缓存一个 `crypto.randomUUID()`，同一计划的重试/双击复用同一值。`npm test` 会把
  实际生成的 `/executions` 请求体交给服务端规范 DTO（`PlanExecute`）校验；旧
  `exec:<plan_id>` 值必须得到 `idempotency_key / uuid_parsing`，修复值必须通过。
  该回归需要 `uv`/`server/.venv`（见“开发与校验”），CI 的 admin-ui job 需提供其一。

## 阶段边界

当前集成基线 `2fe1320` 已包含阶段 B 与产品同源挂载；本目录只按契约调用，不修改
`server/`。本仓库内的 `e2e/` 仍使用测试外壳和浏览器路由桩，用于稳定回归：

- **真实路径**：登录、强制改密、旧会话/旧密码失效、刷新恢复、真实
  `/public-config` 读取和登出在真实 `bb-admin` 上验证。
- **B 交互路径**（探测胶囊、授权恢复、确认弹窗取消/执行、刷新恢复任务、计划
  409 失效）由 Playwright 在浏览器路由层桩接；真实产品入口/SSE 由
  `server/probes/public_browser.mjs` 另行验证，不把桩证据当端到端完成。

## 浏览器证据入口

`e2e/harness.py` 是**仅测试用**同源外壳：包住真实的 `create_admin_app`
（同一 Host/Origin/CSRF/Cookie 边界），在 `/admin/` 提供生产构建，并保持
`/admin/api/*` 不被 SPA fallback 吞掉。它不是产品代码，也不放宽任何安全头；
阶段 B 的正式挂载以 Forge 的实现为准。

`e2e/admin.spec.ts` 使用 1440×900 桌面 Chromium，覆盖真实 A 流程、
桩接 B 流程及 DEA-539 更新界面。更新界面使用真实管理会话验证未启用状态，
并用路由桩验证检查、确认、提交响应丢失、刷新恢复和回滚显示。
截图写入 `.evidence/screens/`（已 gitignore）。运行前需要 Playwright Chromium：

```bash
npx playwright install chromium
npm run test:e2e
```

`e2e/prepare.mjs` 只清理 `admin-ui/.evidence` 与 `test-results` 下的旧产物，并为
每次运行创建隔离的管理数据库。

`npm run test:e2e:profiles` 通过产品入口验证 DEA-538 的分页、资料读回和危险操作。
测试仅在回环上运行，通过业务 API 创建虚构账号和群。保留在
`.evidence/profiles/screens/` 的截图可用于和 DEA-540 v2 A 对照。

## 已知限制

- 没有真实 Cloudflare 账号/DNS/Tunnel，也没有真实公网副作用；本目录 e2e 的 B
  变更仍为路由桩。
- 未验证真实 Arch 提权安装和 Windows UAC/服务生命周期。
- 桩接的 SSE 在快照后结束，页面会显示“实时连接中断”；真实 B 的流由服务端
  持续提供。
- 本目录自测不是独立 QA；最终验收由 Sentinel 在集成 SHA 上执行。
