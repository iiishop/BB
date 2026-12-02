# BB Flutter 客户端

修改 `client/` 下的 Flutter 界面、样式、布局、组件、微交互、动效或过渡前，必须读取根目录 [DESIGN.md](DESIGN.md) 和相关已批准的产品规格。工作区提供 [DESIGN.md v1.3 知识库](mention://doc/a6e55db7-5218-48b1-92a6-beba014fe76e) 与 [UI 和动效验收速查清单](mention://doc/f6800938-f291-4aa7-98c4-ab15a756ea95)。

DESIGN.md v1.3 是 shop iii 于 2026-12-02 批准的正式全局强制基线。外部设计参考、UI Skill、框架默认样式和 Agent 偏好不得覆盖规范。遵循业务、安全、无障碍和审批优先级，保留专项规格中的业务及交互契约，包括纸页导航、ChatWorkspace 分栏与折叠几何及 DEA-481 Space。

复用 `client/lib/config/app_colors.dart` 和 `client/lib/app.dart` 的共享主题、语义令牌和现有组件。按 M-36 先判断动效的必要性与频率，按 M-37–M-45 验证编排、连续操作、减弱动效与性能。禁止装饰性高频入场。按 G-03 直接实施局部可逆规范化改动，基石性决定按 G-02 先取得产品批准。

按 Q-01–Q-06 交付可比的真实运行前后证据，记录适用动效的实际观察、中断复验、性能与未验证项。运行受影响的工程检查，独立验收保留实际环境和版本。静态截图和功能测试不能替代动效验收。

以上规则仅适用于 `client/` 下的 Flutter 界面。Web 管理后台（`admin-ui/`）、服务端（`server/`）与 DSH 插件（`dsh-plugin/`）遵循各自的项目规则。
