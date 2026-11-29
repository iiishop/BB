## 本机服务端更新接口

管理端沿用 DEA-469 的同源 Cookie、Host、Origin、CSRF 及首次改密边界。更新源固定为 `https://github.com/iiishop/BB` 的 `refs/heads/main`。接口位于业务监听之外，路径均以 `/admin/api` 开头。字段和标准错误体以 `server/contract/admin-openapi.json` 为准。

| 请求 | 响应和用途 |
| --- | --- |
| `POST /updates/check`，JSON `{}` | 200。检查实际运行 SHA 与可信 main。只有 `state: available` 带有 `plan`，含 `plan_id`、`running_sha`、`target_sha` 和 Unix 秒 `expires_at`。该请求不会部署。 |
| `POST /updates`，JSON `{plan_id,target_sha,confirmed:true}` | 202。提交确认弹窗中显示的同一完整目标 SHA。已有相同请求返回同一任务当前状态。新查计划取代未确认旧计划。 |
| `GET /updates/current` | 200。`{running_sha,task}`，用于刷新恢复、轮询及请求结果未知时查询。无已确认任务时 `task` 为 null，无法证明正在运行的版本时 `running_sha` 为 null。 |

检查结果包括 `up_to_date`、`remote_unreachable`、`version_unknown`、`local_diverged`、`local_modified`、`unavailable`（普通独立进程启动模式）和 `update_in_progress`。这些状态均无计划。计划过期、失效、目标不匹配、存在其他执行或待恢复任务返回 409。更新能力未配置时执行返回 503。计划只保留到重启或下一次检查，已确认任务和幂等记录跨重启保留。

任务由 `queued` 进入 `deploying`。终态为 `succeeded`（目标进程已运行）、`failed`（切换前失败）、`rolled_back`（失败后旧版已运行）或 `recovery_required`（服务尚待恢复）。终态可带 `issue_code`。请求超时后从 `current` 读取，无需新建任务。只有收到 `succeeded` 且当前运行 SHA 等于该任务目标时才显示目标版本正在运行。

服务端先准备并重新校验目标仍在可信 main 历史上，然后关闭旧监听并等待退出，保存 SQLite 和附件目录的停写快照。目标进程完成真实启动与迁移后，通过私有进程管道报告 SHA。部署版本持久化之前，业务 HTTP 请求收到 503，WebSocket 关闭。目标放行后，恢复使用其当前数据重启相同 SHA。目标放行前发生迁移或启动失败时，管理进程从快照恢复并验证旧进程。旧进程也须在恢复阶段落盘后才重新接收业务请求。

恢复先在业务库所在文件系统生成并校验一份新的 SQLite 文件，再移除失败数据库的日志文件并原子替换业务库。替换前中断时，停写快照保留，管理进程冷启动可以从头重试恢复。

放行业务进程后，管理库终态写入失败时会重新读取同一任务并核对运行 SHA。进程仍在服务时只补写任务状态，保留其已接收的数据。进程退出时记录待恢复，由下一次冷启动使用已提交阶段对应的实时业务数据。

管理资料接口也访问业务库和头像目录。停机前等待已开始的管理资料请求完成，快照和恢复期间该接口暂时返回 `503 business_unavailable`，业务进程放行后恢复访问。
