---
version: alpha
name: BB — Quiet Social
description: 温润、内容优先的自部署即时通信与社交客户端；Quiet Motion 提供轻快、连续、可打断的跨端交互。仅适用于 BB Flutter 客户端，不含 Web 管理后台。
colors:
  primary: "#0E6F68"
  accent: "{colors.primary}"
  on-primary: "#FFFFFF"
  onAccent: "{colors.on-primary}"
  paper: "#F7F5F1"
  surface: "#FFFFFF"
  navShelf: "#FBF8F2"
  navShelfBorder: "#E7E1D7"
  ink: "#161D1E"
  inkMuted: "#5C6A6B"
  inkMutedOnTint: "#526061"
  border: "#E2DED7"
  controlOutline: "#737C77"
  accentDeep: "#0A4F4A"
  accentNight: "#073B37"
  accentSoft: "#E6F0EE"
  chatPaper: "#FCF8F0"
  bubblePeer: "#EFE2CA"
  bubbleMine: "#DFE5D8"
  chatTime: "#706B60"
  success: "#1F7A4D"
  successSurface: "#E9F4ED"
  successBorder: "#B9DCC7"
  warning: "#8A5B00"
  warningSurface: "#FCF4E4"
  warningBorder: "#EAD6A8"
  danger: "#B3261E"
  dangerSurface: "#FBEDEB"
  dangerBorder: "#EFC9C4"
  info: "#365C79"
  infoSurface: "#E8EFF3"
typography:
  display:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "32px"
    fontWeight: 700
    lineHeight: 1.2
  page-title:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "24px"
    fontWeight: 600
    lineHeight: 1.25
  pane-title:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "18px"
    fontWeight: 600
    lineHeight: 1.35
  section-title:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "16px"
    fontWeight: 600
    lineHeight: 1.4
  identity:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "16px"
    fontWeight: 600
    lineHeight: 1.4
  identity-compact:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "14px"
    fontWeight: 600
    lineHeight: 1.4
  body:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "14px"
    fontWeight: 400
    lineHeight: 1.5
  reading-chat:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "16px"
    fontWeight: 400
    lineHeight: 1.5
  reading-editorial:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "16px"
    fontWeight: 400
    lineHeight: 1.6
  secondary:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.45
  meta:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "12px"
    fontWeight: 400
    lineHeight: 1.4
  label:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "14px"
    fontWeight: 600
    lineHeight: 1.35
  label-compact:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "12px"
    fontWeight: 500
    lineHeight: 1.35
  badge:
    fontFamily: system-ui, -apple-system, "Segoe UI", "PingFang SC", "Microsoft YaHei", "Noto Sans CJK SC", sans-serif
    fontSize: "11px"
    fontWeight: 600
    lineHeight: 1.2
  code:
    fontFamily: ui-monospace, "SFMono-Regular", Consolas, "Liberation Mono", monospace
    fontSize: "14px"
    fontWeight: 400
    lineHeight: 1.5
  code-compact:
    fontFamily: ui-monospace, "SFMono-Regular", Consolas, "Liberation Mono", monospace
    fontSize: "13px"
    fontWeight: 400
    lineHeight: 1.5
rounded:
  micro: "6px"
  compact: "8px"
  media: "12px"
  compact-field: "12px"
  brand: "14px"
  field: "14px"
  button: "16px"
  bubble: "18px"
  card: "20px"
  panel: "28px"
spacing:
  micro: "2px"
  xs: "4px"
  sm: "8px"
  smPlus: "12px"
  md: "16px"
  lgPlus: "20px"
  lg: "24px"
  xl: "32px"
  xxl: "48px"
  xxxl: "64px"
motion:
  pressIn:
    duration: "70ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  pressOut:
    duration: "120ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  micro:
    duration: "120ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  state:
    duration: "160ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0, 0, 1)
  local:
    duration: "200ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0, 0, 1)
  routeEnter:
    duration: "260ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  routeExit:
    duration: "220ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  popoverEnter:
    duration: "180ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  popoverExit:
    duration: "140ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  dialogEnter:
    duration: "240ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  dialogExit:
    duration: "200ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  sheetEnter:
    duration: "280ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.32, 0.72, 0, 1)
  sheetExit:
    duration: "220ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.32, 0.72, 0, 1)
  sharedMedia:
    duration: "280ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0, 0, 1)
  sharedMediaExit:
    duration: "240ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0, 0, 1)
  layoutMajor:
    duration: "360ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0, 0, 1)
  reducedFade:
    duration: "80ms"
    delay: "0ms"
    timingFunction: linear
  navigationIndicator:
    duration: "200ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.2, 0.8, 0.2, 1)
  instant:
    duration: "0ms"
    delay: "0ms"
    timingFunction: linear
  frequentState:
    duration: "100ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  peerSwap:
    duration: "120ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  tooltipEnter:
    duration: "125ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.23, 1, 0.32, 1)
  onScreenMorph:
    duration: "200ms"
    delay: "0ms"
    timingFunction: cubic-bezier(0.77, 0, 0.175, 1)
components:
  app-canvas:
    backgroundColor: "{colors.paper}"
    textColor: "{colors.ink}"
    typography: "{typography.body}"
  button-primary:
    backgroundColor: "{colors.primary}"
    textColor: "{colors.on-primary}"
    typography: "{typography.label}"
    rounded: "{rounded.button}"
    padding: "{spacing.md}"
    height: "48px"
  button-primary-auth:
    backgroundColor: "{colors.primary}"
    textColor: "{colors.on-primary}"
    typography: "{typography.label}"
    rounded: "{rounded.button}"
    padding: "{spacing.md}"
    height: "56px"
  button-secondary:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.accentDeep}"
    typography: "{typography.label}"
    rounded: "{rounded.button}"
    padding: "{spacing.md}"
    height: "48px"
  button-quiet:
    backgroundColor: "{colors.paper}"
    textColor: "{colors.accentDeep}"
    typography: "{typography.label}"
    height: "48px"
  button-danger-confirm:
    backgroundColor: "{colors.danger}"
    textColor: "{colors.on-primary}"
    typography: "{typography.label}"
    rounded: "{rounded.button}"
    padding: "{spacing.md}"
    height: "48px"
  icon-button-touch:
    textColor: "{colors.inkMuted}"
    size: "48px"
  icon-button-pointer:
    textColor: "{colors.inkMuted}"
    size: "32px"
  input-default:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.ink}"
    typography: "{typography.body}"
    rounded: "{rounded.field}"
    padding: "{spacing.smPlus}"
    height: "48px"
  list-row:
    backgroundColor: "{colors.paper}"
    textColor: "{colors.ink}"
    typography: "{typography.identity}"
    padding: "{spacing.smPlus}"
    height: "48px"
  list-row-selected:
    backgroundColor: "{colors.accentSoft}"
    textColor: "{colors.ink}"
    typography: "{typography.identity}"
    rounded: "{rounded.compact}"
    padding: "{spacing.smPlus}"
    height: "48px"
  list-row-meta:
    textColor: "{colors.inkMuted}"
    typography: "{typography.meta}"
  avatar-default:
    size: "40px"
  avatar-compact:
    size: "32px"
  chat-transcript:
    backgroundColor: "{colors.chatPaper}"
    textColor: "{colors.ink}"
    typography: "{typography.reading-chat}"
  chat-bubble-peer:
    backgroundColor: "{colors.bubblePeer}"
    textColor: "{colors.ink}"
    typography: "{typography.reading-chat}"
    rounded: "{rounded.bubble}"
    padding: "{spacing.smPlus}"
  chat-bubble-mine:
    backgroundColor: "{colors.bubbleMine}"
    textColor: "{colors.ink}"
    typography: "{typography.reading-chat}"
    rounded: "{rounded.bubble}"
    padding: "{spacing.smPlus}"
  chat-bubble-meta-peer:
    backgroundColor: "{colors.bubblePeer}"
    textColor: "{colors.inkMutedOnTint}"
    typography: "{typography.meta}"
  chat-bubble-meta-mine:
    backgroundColor: "{colors.bubbleMine}"
    textColor: "{colors.inkMutedOnTint}"
    typography: "{typography.meta}"
  chat-group-time:
    backgroundColor: "{colors.chatPaper}"
    textColor: "{colors.chatTime}"
    typography: "{typography.meta}"
  space-post:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.ink}"
    typography: "{typography.reading-editorial}"
    rounded: "{rounded.card}"
    padding: "{spacing.md}"
  media-thumbnail:
    rounded: "{rounded.media}"
  navigation-shelf:
    backgroundColor: "{colors.navShelf}"
    textColor: "{colors.inkMuted}"
    typography: "{typography.label-compact}"
  navigation-selected:
    backgroundColor: "{colors.accentSoft}"
    textColor: "{colors.accentDeep}"
    typography: "{typography.label-compact}"
  status-success:
    backgroundColor: "{colors.successSurface}"
    textColor: "{colors.success}"
    typography: "{typography.secondary}"
  status-warning:
    backgroundColor: "{colors.warningSurface}"
    textColor: "{colors.warning}"
    typography: "{typography.secondary}"
  status-danger:
    backgroundColor: "{colors.dangerSurface}"
    textColor: "{colors.danger}"
    typography: "{typography.secondary}"
  status-info:
    backgroundColor: "{colors.infoSurface}"
    textColor: "{colors.info}"
    typography: "{typography.secondary}"
  dialog:
    backgroundColor: "{colors.surface}"
    textColor: "{colors.ink}"
    typography: "{typography.body}"
    rounded: "{rounded.panel}"
    padding: "{spacing.lg}"
---

# BB 产品设计语言与 UI 工程规范

**Quiet Social — 温润的内容优先型极简主义**

版本：v1.3 · 2026-12-03（Design Engineering Integration；在 v1.2 上整合 Emil Kowalski 的动效决策、编排与审查方法） · **正式全局强制基线：经产品负责人 shop iii 于 2026-12-02 批准**  
范围：BB Flutter 客户端（Android、Windows、Linux、macOS，以及适用的窄窗、平板与折叠屏形态）。不包含 Web 管理后台、服务端部署工具、DSH 插件工具界面。  
代码基线：[`iiishop/BB@0ee3675a622fd424f863a0264e28e80c8f3380a5`](https://github.com/iiishop/BB/tree/0ee3675a622fd424f863a0264e28e80c8f3380a5)；读取当前 main 中的产品说明、主题、核心布局与代表性组件、已批准产品规格与 QA 文档。仓库中的截图为历史资料，不作为当前视觉验收基线。本文未启动客户端或实测当前运行界面，不宣称已完成 UI 改造或通过验收。

> 本文件是跨页面设计规范，不是逐页改版任务书。批准后，所有新建与改造的 UI 都必须遵循本规范。现有业务行为、权限、状态语义及已批准的具体交互不得因视觉优化而改变。

**规范格式**：Google DESIGN.md `alpha` 是上方 YAML 的格式版本；BB 产品规范版本是 v1.3，两者不可混淆。本版使用官方颜色、字体、圆角、间距、动效与组件令牌结构，标准英文二级标题便于工具识别，中文条文供 Agent 和人工执行。保留 v1.2 全部既有规则 ID；修订适用动效条款及令牌，并补充 M-36～M-46、G-06、Q-06，以便追踪历史评审。

**单一权威与单位映射**：批准后，仓库根目录 `DESIGN.md` 是 BB 客户端的唯一全局设计规范；YAML 是可直接序列化的默认令牌，中文规则说明适用条件、范围、允许的变体、业务优先级和例外。`px` 在此仅为 DESIGN.md 标准序列化单位，Flutter 按相同数值映射为 logical dp，字号/行高仍响应系统缩放；不得按物理像素或 DPR 再乘除。`height` 表示相应控件的默认最小高度而非裁切用固定高度；`size` 表示标称尺寸或命中区域（按组件名区分）；`padding` 是标称内联间距，非强制四边等值。正文中的区间、每轴 padding、动态圆形/胶囊、布局断点、阻尼弹簧、手势路径与原生状态约束继续以对应中文条文为准，YAML 不假装覆盖这些表达能力。

**格式来源**：[Google DESIGN.md 规范](https://github.com/google-labs-code/design.md/blob/main/docs/spec.md)；[VoltAgent awesome-design-md](https://github.com/VoltAgent/awesome-design-md) 仅作为格式与设计参考库，不引入其任何品牌皮肤、字体资产或外部设计规则作为 BB 的强制标准。本版不改变 v1.2 的视觉设计方向，不扩大范围，也不新增深色主题或业务功能。动效方法参考 [Emil Kowalski / skills](https://github.com/emilkowalski/skills)；仅吸收可迁移的设计工程原则，BB 的具体 Flutter 实现、参数及例外以本文为准。

## Overview

### 0. 如何使用本规范

- **MUST（强制）**：违反即视为设计缺陷，不能以主观审美、开发方便或局部截图好看为由跳过。
- **SHOULD（默认）**：应遵守；若产品内容、平台可用性或已批准的交互确有需要，可以例外，但必须记录理由、影响范围与验证证据。
- **MAY（自由）**：可由实现 Agent 自主决定，只要不违反更高层规则。
- 优先级：安全、权限及现有已批准的产品语义 > 可访问性与功能可用性 > 本文件的全局设计原则 > 具体默认参数 > 局部美化。若存在真实冲突，不得偷偷改变更高层规定；提出最小例外或决策项。第 8 节动效参数为目标基线，具体交互的既有批准契约仍优先。
- 文中数值均为 Flutter logical pixels（dp），不是设备物理像素；字号随系统文字缩放，边框除注明外为 1 dp。数值是建议的统一基线，不代表仓库所有现有页面已经达到该值。
- 每条规则以领域 ID 标识，PR、设计评审及 QA 缺陷引用相应 ID。本文中未规定的视觉常量不能自动视为自由发挥：优先复用现有令牌与组件，确有新角色才扩展设计系统。

### 1. 产品定位决定设计语言

#### 1.1 BB 是什么

BB 是一个可由用户自行部署服务器的日常社交和即时通信产品。其核心能力是会话、群组、BB 空间中的表达与互动、个人身份以及通知。人类和 Agent 可以通过各自的 BB 账号参与同一套社交活动；不接模型也可以正常使用 BB。数据所在的服务器、账号归属和权限边界属于真实的产品能力，而不只是宣传标签。

因此 BB 的中心不是模型、工作流、控制台或者服务器技术本身，而是**关系、对话、表达和内容**。设计需要适应短消息、高频操作、长文本、图片、技术性 Markdown、群组讨论、个人动态与跨端阅读，而不能只对精心挑选的短文本演示样例好看。

#### 1.2 产品目标与相应视觉决策

| 产品目标 | 设计决策 | 必须避免 |
| --- | --- | --- |
| 像日常通讯软件一样自然、长时间使用 | 温和中性色、稳定的信息布局、适度紧凑的列表、低噪声视觉反馈 | 大面积高饱和色、持续动效、占据阅读区的装饰 |
| 人类与 Agent 共存，而非人机二元工具 | 一致的头像、身份、会话、消息和互动体系；真实身份属性按需展示 | 专门的 AI 聊天外观、默认机器人插画、模型品牌成为视觉中心 |
| 私人部署、可信的社交环境 | 清楚表达服务器、身份、权限、连接及操作结果，技术信息按需披露 | 把自托管变成终端风或控制台风；隐藏风险或把状态模糊成绿点 |
| 空间提供表达、记录与关系互动 | 编辑式阅读流、作品内容优先、尊重媒体原貌、作者信息明确 | 营销式 Bento 卡片、推荐流视觉暗示、强刺激互动设计 |
| 同一个产品跨端使用 | 共用颜色、文字、组件语法；布局随可用空间与输入方式自适应 | 手机界面直接拉伸到桌面；不同平台各自创造独立风格 |

#### 1.3 设计风格：Quiet Social

- 主体：现代功能主义极简（Modern Functional Minimalism），使用稳定对齐、适度信息密度和低视觉噪声。
- 气质：温润自然的极简（Warm / Soft Minimalism），保留现有暖纸、墨色与深青绿的品牌资产，但不做真实纸纹、厚重拟物或怀旧文具。
- 内容：编辑式排版（Editorial UI），尤其用于空间、长消息、资料、图文内容；界面容器让位于文字、作者和图片。
- 功能：即时通讯的高效交互范式，尤其用于聊天、列表、通知、输入和检索。需要紧凑时，应优先压缩装饰和无意义间距，而非缩小文字或可点击范围。

**D-01 MUST**：内容优先。界面的品牌感来源于克制的配色、排版、导航和组件一致性，而不是反复出现 Logo、装饰图案、插画或口号。头像、用户图片、文章等内容可以具有丰富个性，UI 外壳不得与其竞争。

**D-02 MUST**：不复制某个产品的一整套外观，也不把 Material 3 默认视觉当作 BB 的品牌。Material 组件可用于底层语义、交互、状态、无障碍及可维护性，样式由 BB 设计系统控制。

**D-03 MUST**：禁止把以下手法作为全局风格：大面积渐变、毛玻璃/液态玻璃、霓虹发光、粗黑描边与硬阴影、每块内容都卡片化、任意彩色边框、无意义的胶囊标签、炫技型动画、营销式巨型标题。用户上传内容、原图预览、必要媒体遮罩与明确状态反馈不受这些装饰性禁令的机械限制。

**D-04 MUST**：人类与 Agent 适用同一套通用视觉组件。不得仅凭账号是 Agent 就改变气泡颜色、正文布局、头像形状、消息权重或赋予更高交互优先级。真实且必要的身份说明可用中性的次级文本或图标，不虚构识别或能力；尊重已批准的身份和标识规则。

**D-05 MUST**：保留现有 BB 标识；不要自行设计新 Logo、重命名产品或修改全局导航的信息架构。品牌新方案、全局主题和重大交互调整须由人类批准。


## Colors

YAML 中 `primary` 对应 `AppColors.accent`，`on-primary` 对应 `onAccent`。同一角色的命名别名引用同一值；将语义映射到 Flutter `ColorScheme` 或已有 `AppColors`，不另建第二套主题。`chatTime` 是修正后的目标值，不是对旧源码现值的声称。

### 3. 颜色与材质规范

#### 3.1 亮色主题令牌

现有 `AppColors` 的暖纸和青绿色是设计资产。默认沿用，而不是重新造调色盘。下表区分 **沿用** 与 **拟新增/修正**，以便 Agent 不把新建议误认为已经存在的代码。命名是语义名称；现有类成员应复用或建立别名，避免生成两套相互冲突的常量。

| Token（或既有成员） | HEX | 职责 | 来源 |
| --- | --- | --- | --- |
| `paper` | `#F7F5F1` | 应用主底色 | 沿用 |
| `surface` | `#FFFFFF` | 内容表面、输入与需要分离的面板 | 沿用 |
| `navShelf` | `#FBF8F2` | 导航承载面 | 沿用 |
| `navShelfBorder` | `#E7E1D7` | 导航分界 | 沿用 |
| `ink` | `#161D1E` | 正文、标题及主要图标 | 沿用 |
| `inkMuted` | `#5C6A6B` | 常规辅助文字及次级图标 | 沿用 |
| `inkMutedOnTint` | `#526061` | 浅彩色背景上的辅助文字 | 新增 |
| `border` | `#E2DED7` | 不承担识别任务的分隔线、弱边界 | 沿用 |
| `controlOutline` | `#737C77` | 必须清楚识别的控件边界（仅在需要时） | 新增 |
| `accent` | `#0E6F68` | 品牌主色、主操作、选中/聚焦、链接 | 沿用 |
| `accentDeep` | `#0A4F4A` | 更深的主色文字、强交互状态 | 沿用 |
| `accentNight` | `#073B37` | 既有极深强调色，不作为常规页面背景 | 沿用 |
| `accentSoft` | `#E6F0EE` | 选中、引用/互动的淡色强调 | 沿用 |
| `onAccent` | `#FFFFFF` | 主色实底上的文字/图标（可别名 `surface`） | 新语义名 |
| `chatPaper` | `#FCF8F0` | 聊天记录表面 | 沿用 |
| `bubblePeer` | `#EFE2CA` | 对方消息浅米色 | 沿用 |
| `bubbleMine` | `#DFE5D8` | 自己消息浅鼠尾草绿 | 沿用 |
| `chatTime` | `#706B60` | 聊天分组时间文字 | 修正旧值 `#8B8577` |
| `success` / `successSurface` / `successBorder` | `#1F7A4D` / `#E9F4ED` / `#B9DCC7` | 已证实成功/正常 | 沿用 |
| `warning` / `warningSurface` / `warningBorder` | `#8A5B00` / `#FCF4E4` / `#EAD6A8` | 注意、待确认、不确定结果 | 沿用 |
| `danger` / `dangerSurface` / `dangerBorder` | `#B3261E` / `#FBEDEB` / `#EFC9C4` | 失败、破坏性操作、需注意的危险 | 沿用 |
| `info` / `infoSurface` | `#365C79` / `#E8EFF3` | 有必要区别的普通信息提示 | 新增，非必用 |

**C-01 MUST**：应用外壳以 `paper`、`surface`、`ink`、`inkMuted` 为主。所有功能性颜色须通过语义令牌取得，禁止在页面文件中散布新 HEX、未经管理的 `Colors.grey` 或 `Colors.teal` 等。平台/媒体内容、用户生成头像色、受保护的既有配色、纯透明值等属于明确例外，仍需保证文字对比度。

**C-02 MUST**：青绿色用于可操作链接、选中态、主操作、强调的交互状态，不用于默认大面积正文、普通辅助数字或任意装饰标题。整个页面不同时争夺多种品牌主色。导航选中、主操作和链接可共享主色但通过面积、形状和字重区分。

**C-03 MUST**：语义色表示真实事实。成功色只用于已证实成功；警告色用于需要注意或结果不确定；危险色用于失败、危险操作和需要紧急关注的真实事项。未读数量根据既有产品规则使用通知红点/数字和会话未读计数，不能把所有在线、已读、待处理统一做成红点。任何重要状态都必须有非颜色表达（文本、图标形状、语义标签等）。

**C-04 MUST**：聊天气泡默认使用 `bubblePeer` 与 `bubbleMine`，均用 `ink` 正文。长消息、代码、技术说明与图片不额外按发送者类型上色。待确认、失败、引用定位等状态采用受控的语义边界和反馈，不把正常气泡永久改成高饱和色块。

**C-05 MUST**：普通文字及其实际背景的 WCAG AA 对比度目标 ≥ 4.5:1；大号文字 ≥ 3:1（约 24 CSS px 常规或 18.7 CSS px 粗体的 WCAG 定义，Flutter 端不得仅凭 18 dp 半粗就擅自降低标准）；传达必要信息的图标、焦点与控件边界对相邻颜色 ≥ 3:1，禁用状态等标准例外按场景处理。BB 默认对所有常规文字采用 4.5:1。弱分割线不承担控件识别或状态识别任务，故可较低对比度。占位文字、提示和次级元数据仍须可读。

计算依据：使用 sRGB 相对亮度公式与 `(Lmax+0.05)/(Lmin+0.05)`。现有 `inkMuted` 对 `paper` 约 5.17:1，但对 `bubblePeer` 约 4.40:1、对 `bubbleMine` 约 4.38:1；故新增浅色面辅助文字令牌。旧 `chatTime` 对 `chatPaper` 约 3.47:1，拟修正值约 5.00:1。`accent` 对白色约 6.01:1。上述仅为指定色值的计算，不代替运行界面的实际颜色、透明叠加及无障碍验证。

**C-06 MUST**：默认材质为不透明、平面、无纹理表面。普通列表行、消息气泡、导航、内容卡不加阴影；只有弹层、菜单、浮动控件等真实层级需要时允许柔和阴影。选中态优先使用 `accentSoft` 或明确的边界标记；悬停与按下使用同色系状态层，不改变布局尺寸。不得以不可见边框和微弱背景色作为唯一识别手段。

**C-07 SHOULD**：若未来加入深色主题，必须通过同一套语义令牌重新定义各角色，不直接反转颜色或在各页面写亮/暗判断。当前 `buildAppTheme()` 为亮色基线；本任务不要求新增深色主题，但不得写死阻碍后续主题化的逻辑。深色令牌、媒体处理与对比度须另行评审批准。


## Typography

YAML 的字体族为跨工具的系统字体回退描述，不是要求将 CSS 字体族字符串原样传给 Flutter。普通字体遵循 T-01；`reading-chat`、`reading-editorial`、`identity-compact`、`label-compact`、`code-compact` 表达 v1.1 已允许的角色变体。紧凑标题栏复用 `pane-title`，代码正文可在 13–14 dp 的既有范围内选用对应令牌。

### 4. 字体、文字与图标

#### 4.1 字体体系

**T-01 MUST**：所有常规界面使用一套统一的无衬线字体策略。优先平台系统无衬线及正确的中文字体回退（如 PingFang SC / Microsoft YaHei / Noto Sans CJK SC 等，取决于平台实际字体可用性）；必须验证中英混排、汉字、数字、符号和 emoji，不强制下载或更换字体。代码和需要精确比较的技术标识允许一套等宽字体及相应中文回退；代码字体不能影响普通正文。用户内容保留语义化的 Markdown 样式。

**T-02 MUST**：字体按语义角色取值，不按页面重复定义相同的 `TextStyle`。现有 `TextTheme` 中的 14.5、15.5、16.5 等值是待统一的实现现状；建议的目标尺度如下。迁移时以角色映射替换，而非机械搜索替换所有数字。

| 角色 | 字号 / 字重 | 行高倍率 | 使用边界 |
| --- | --- | --- | --- |
| Display | 32 / 700 | 1.20 | 欢迎、首次登录等低频独立界面；普通聊天页不使用 |
| Page title | 24 / 600 | 1.25 | 独立内容页面/高层标题；紧凑标题栏用 18 |
| Pane title | 18 / 600 | 1.35 | 会话页、分栏标题、弹窗标题 |
| Section title | 16 / 600 | 1.40 | 内容分组、重要区块 |
| Identity/title | 16 / 600 | 1.40 | 昵称、群名、列表主文本（普通密集行可用 14） |
| Body | 14 / 400 | 1.50 | 普通界面正文、表单值、短说明、列表正文 |
| Reading body | 16 / 400 | 1.50–1.65 | 聊天、空间正文、长文本；聊天默认 1.50，编辑式阅读可取 1.60 |
| Secondary | 13 / 400 | 1.45 | 预览、帮助、次要说明 |
| Meta | 12 / 400 | 1.40 | 时间、计数、账号号、辅助状态 |
| Label | 14 / 600 | 1.35 | 普通操作按钮、字段标签；紧凑标签 12 / 500 |
| Badge | 11 / 600 | 1.20 | 小型未读数量等短字符，不得用于正常可读正文 |
| Code | 13–14 / 400 | 1.50 | 代码与日志，保持清楚的字符区别 |

**T-03 MUST**：常规界面仅使用 400、500、600、700 四个字重角色；字体不支持某字重时允许系统近似。600 表示名称/标题/按钮，700 仅用于低频展示级标题和确实必要的强数字或未读强调。不得整段加粗，用户发送的 Markdown 强调除外。普通中文不使用大字距或全大写标签；Latin 大写短标识也仅在语义确有必要时使用。

**T-04 MUST**：正文不依赖超小字号或透明度来建立层级；辅助文本默认 12–13 dp。不可为避免溢出而自动缩小主内容字号。允许长名称、数字计数、预览按内容角色换行或截断，并提供实际完整信息的获取路径；不可截断关键状态、危险操作结果、关键确认信息或待发送内容。字号需响应系统缩放。

**T-05 MUST**：同一组件的所有同角色文字有同字号、字重、行高和色值。相邻的标题与正文采用左对齐和稳定间距，不随内容长度改变字号。对长段落使用自然换行，中文不做两端强行撑满。普通数字与正文使用主字体；可比较数字优先使用 tabular figures (`FontFeature.tabularFigures()`，字体不支持则用合适数字列方案)。账号、群号等不是需要右对齐比较的数值。

#### 4.2 图标

**T-06 MUST**：采用一套视觉一致的简洁圆角/线性图标家族（优先现有 Material rounded 和已批准的 BB 自定义图标）。普通状态为线性或中性色图标，选中态允许同家族实心变体。禁止同一工具栏混合多种线宽、复杂度、光学尺寸、彩色 emoji 和不同风格的第三方图标。用户内容中的 emoji 不受限制。

**T-07 MUST**：标准操作图标 20–24 dp，列表/元数据图标 16 dp，状态点 6–8 dp；图标视觉尺寸与命中区域分离。普通图标按钮触摸目标至少 48×48 dp，桌面鼠标模式常规命中目标至少 32×32 dp。图标含义不明确或重要动作必须有文字标签或可访问名称，桌面悬停提示不可代替触摸入口。图标与文字水平组合间距默认 8 dp，紧凑辅助组合 4 dp。


## Layout

### 5. 布局、对齐、间距与密度

#### 5.1 对齐是硬约束

**L-01 MUST**：主阅读方向为左至右、上至下；对中文/英文 BB 界面，默认左对齐。实现尽量采用 `start/end` 方向感知属性，避免以后国际化时重写。一个页面中的标题、列表主体、正文起始线、字段标签与同层区块必须共享清晰的对齐基线。居中的是整个阅读容器，而不是容器内的文字。

| 信息类型 | 默认对齐 | 具体规定 |
| --- | --- | --- |
| 页面标题、区块标题、正文、昵称、会话名称、摘要 | 左 | 同级元素沿公共基线；不因某一行短而单独居中 |
| 时间、日期、列表尾部的未读数、更多入口 | 右侧槽位 | 同类列表中固定尾部对齐边界；时间与数量不侵占名称空间；窄端可按同一模板换行 |
| 头像、状态标识 | 左侧槽位或消息所属侧 | 同角色同大小，文字首行与头像合理垂直对齐；列表行使用稳定头像列 |
| 表单字段名、输入值、说明、错误 | 左 | 标签在输入前或上方；即使账号号、端口等是数字字符，也从左开始编辑 |
| 可比较的数字列、金额、数量、单位相同的指标 | 右 | 使用等宽数字，列内精度与单位一致；`123` 作为 ID 不属于此类 |
| 横向工具栏 | 左：标题/上下文；右：操作组 | 主操作默认靠操作组尾部；相关操作聚类，危险动作单独隔离 |
| 图片/图文、引用、代码 | 与所属正文左边界对齐 | 不将图片无故居中或固定拉宽；代码保持原始缩进 |
| 自己的聊天气泡 | 气泡整体右对齐 | 气泡内部正文仍左对齐；不得把文字本身设成右对齐 |
| 对方的聊天气泡 | 气泡整体左对齐 | 气泡内部正文左对齐；群聊发送者标签与正文构成统一组 |
| 会话分组时间、真正的系统分隔提示 | 居中 | 低权重、小字号；与正常消息视觉区分，不做人物气泡 |
| 按钮内容、头像文字、图标、独立空状态 | 居中或按组件角色 | 按钮图标/标签整体居中；空状态文案短时可居中，长说明改为左对齐 |
| 导航列表 | 图标与标签按固定槽位对齐 | 竖向窄轨或底部栏的单个目的地内允许图标和文字居中 |

**L-02 MUST**：同一列表结构使用三槽模型：leading（头像/图标）、main（名称/摘要/状态文字）、trailing（时间/计数/操作）。main 必须可伸缩（如 `Expanded`），leading 与 trailing 不随主文本长度任意移动。避免对整行使用无约束的 `spaceBetween` 导致文字与操作挤压。多行信息按角色对齐；若长名称发生截断，时间、计数及关键入口仍可访问。

**L-03 MUST**：按钮、输入框、图标组合进行光学对齐。单行工具栏的图标中心对齐文字行盒中心；多行内容按第一行/顶部基线对齐，不把头像垂直居中到整段长文。并列按钮同角色同高度；同列字段、表单值和边界保持对齐。允许特定图标有光学校正（不超过 1–2 dp，须在共享组件中实现），不得用散乱偏移修补错误布局。

#### 5.2 间距令牌

| 角色 | 默认值（dp） | 使用场景 |
| --- | ---: | --- |
| micro | 2 | 极紧密图标/计数、精确光学校正，不作为页面间距 |
| xs | 4 | 一组文字的紧密关系、图标与短计数、同组微距 |
| sm | 8 | 相关元素、名称与详情、一般图标与文字 |
| smPlus | 12 | 头像与正文、紧凑列表行内边距、一般内容间隔 |
| md | 16 | 常规组件内边距、移动端页面边距、普通行间隔 |
| lgPlus | 20 | 较舒展内容容器的内边距、受控特殊间隙 |
| lg | 24 | 不同信息组、桌面内容区默认边距 |
| xl | 32 | 不同大区块、宽屏页面留白 |
| xxl | 48 | 低频独立页面的大区块或标题间距 |
| xxxl | 64 | 低频大面积留白上限参考，不用于高频列表 |

**L-04 MUST**：所有可复用间距使用上述尺度；扩充当前 `AppSpacing` 的语义成员，而非在组件中随意写 13、17、23 等数值。2 dp 仅用于微距、线宽、光学处理，不扩散为通用网格。分屏 grip、媒体宽高比、折痕位置、内容自适应尺寸、现有已批准精确交互几何不是普通 spacing，允许专用命名常量。

**L-05 MUST**：相关元素之间的距离必须小于不同信息组之间的距离。一般同组 4–8 dp，组内独立内容 12–16 dp，组间 24–32 dp。不要在相关的字段标签和输入框之间放 24 dp，却在两个无关卡片间只留 4 dp。优先用留白分组，其次弱分隔线，最后才是完整卡片。

**L-06 MUST**：为同类内容维持统一行距、行高规则和边距，不通过 `Spacer` / `Expanded` 把短列表项撑满整个页面。列表行可因多行内容与文字缩放而增长；同一模板不能因标题不同而随机跳变。不要给每条短消息或每个列表行预留过大空白。

#### 5.3 内容宽度与密度

**L-07 SHOULD**：在宽屏上约束阅读行长，中文长文一般每行约 28–42 个全角字，英文约 45–75 个字符（以实际字号和字形为准，不作为字符硬截断）。单列长文阅读容器建议 600–760 dp；必要时对代码/宽媒体提供独立的宽度或横向滚动能力。背景及工具栏可铺满，阅读正文不要随显示器无限变宽。

**L-08 SHOULD**：手机常规外边距 16 dp（极窄布局可以 12 dp）；宽屏面板内边距 24 dp，紧凑并列面板 16 dp。列表的默认行高为单行 48 dp、两行 64–72 dp（触摸）；鼠标环境可采用单行 40 dp、两行 56–64 dp，但不能牺牲文字可读性和命中区域。它们是初始/最小值而非固定高度。头像、摘要和状态较复杂时自然增长。

**L-09 MUST**：高频聊天、会话和通知列表保持紧凑，低频登录、资料、编辑表单和独立确认界面可以更舒展。两者共享设计语法，而非所有组件套用相同大号卡片。默认不设置多个视觉主题来区分功能模块。

### 8.1 自适应与平台约束

**A-01 MUST**：布局取决于实际可用空间、输入设备、折痕和系统安全区，不根据设备名称或操作系统写死页面。Flutter 使用 `LayoutBuilder`、`MediaQuery` 与现有 display feature / workspace 逻辑。导航与核心内容形态根据场景变化，但颜色、字体、组件与信息语义不变。

当前源码中已有 `SpaceBreakpoints`（compact 720、masterDetail 900、minPane 320、composeTwoColumn 1000）与 `ChatWorkspace`（普通分屏条件 900、折叠设备使用实际显示宽度 720、折叠 handle 20 dp 的既定占位以及 360ms 过渡），`HomeView` 的 rail 宽度为 92 dp。**这些是既有基线而非本文重新设计的数值**；其判定空间并不完全相同，不能机械合并成一个全局 `900` 阈值。延续已有布局契约，修改必须有实际必要和专项测试。

**A-02 MUST**：紧凑形态保持单栏、合理返回路径和可达导航；宽屏可采用导航轨、列表与详情主从布局，各自独立滚动。没有选中的对象时，不保留纯装饰的巨大空栏，遵守具体已有行为。不可把手机内容放大拉伸，也不可在折叠状态强制多栏。折痕/铰链/遮挡区不得放置必须交互的元素。

**A-03 MUST**：窗口 resize、旋转、折叠展开、键盘弹出、分栏折叠、切换页面等不应意外丢失选中会话、消息锚点、滚动位置、草稿、图片顺序、回复对象、筛选、评论定位和正在查看的媒体；更不得生成新的浏览/已读/确认操作、重复发送或改变权限。保留业务操作与展示生命周期的边界。

**A-04 MUST**：触摸可达性不能依赖 hover；桌面支持鼠标、键盘、焦点指示、现有快捷键和可用的上下文菜单。滚动与点击区域不得互相遮挡。一般触摸目标 ≥48×48 dp，鼠标 ≥32×32 dp；现有已批准的窄分栏手柄等专用控制、长文内链接等存在明确场景例外，但必须可达并验证替代交互（例如键盘/可见按钮）。不可覆盖系统返回、IME、窗口栏或平台无障碍行为。

**A-05 MUST**：有明确状态、因果或空间变化的交互应遵循 §8.2–8.10 的 Quiet Motion 设计系统；必须实现适用的微交互与转场，不仅审核静态样式。动效不得阻断连续操作、重新播放历史内容或改变已批准业务行为。

**A-06 MUST**：尊重系统减弱动效、字体缩放和键盘导航。系统禁用动画时，使用即时切换或必要的低运动替代，不改变最终状态。普通布局在文字缩放 1.0、1.3、2.0 时应能完成主要任务；允许换行、增加行高或滚动，不得把用户字体强制缩回 1.0。只在确有技术限制的图形场景使用明确适配方案。

**A-07 MUST**：`DisplayFeatureType.cutout`（摄像头挖孔/刘海）仅由系统安全区（`SafeArea` / `MediaQuery.padding`）处理，严禁参与折叠分栏或半屏裁切；折痕与铰链判定统一复用 `client/lib/ui/display_features.dart`（`isFoldFeature` / `isFlatFoldFeature`），禁止业务页面另写裸遍历。无物理遮挡的平展 `DisplayFeatureType.fold` 在 `< 720 dp` 窄态保持全宽单栏，横屏平展水平 `fold` 在各宽度保留全高，仅真实物理遮挡（`hinge`）或半开姿态按可用区域避让。骑在导航轨边框的装饰组件须以轨道外框几何坐标为锚点基准，受侧边系统安全区（`padding.left`）影响的内部图标与内容应在锚点内部应用 `SafeArea`，且涉及此类改动须在非零侧边安全区及模拟挖孔/平展折痕下复验标记位置、图标居中与边缘命中区。


## Elevation & Depth

BB 通过暖纸与白色表面的明度差、留白和必要细边界表达真实层次，而非为普通列表、消息和内容制造浮起效果。层级及强调依据以下规则；阴影的具体限制见 C-06 与 S-04。

### 2. 全局视觉层级与强调规则

**H-01 MUST**：每个操作上下文必须有明确的视觉中心。聊天是消息和输入，内容阅读是作者、正文及媒体，列表是对象名称与摘要，配置/表单是当前要完成的任务。标题栏、导航、状态信息不得无缘无故比内容更醒目。

**H-02 MUST**：使用下列优先级，不得通过随意增大字号、颜色、字重实现强调。

| 视觉层级 | 对应内容 | 实现方式 |
| --- | --- | --- |
| L1 紧急且影响任务 | 发送失败、权限阻断、必须处理的风险、必要确认 | 语义色 + 文本/图标 + 明确恢复操作；局部醒目，不整屏制造警报 |
| L2 当前任务主操作 | 当前可执行的发送、发布、保存或确认 | 主色实底或明确主操作样式；一个上下文通常最多一个主操作 |
| L3 主内容 | 昵称、消息、说说正文、会话名称、关键结果 | 墨色正文；主要名称或标题用中等/半粗字重，长正文常规字重 |
| L4 辅助操作/选择 | 搜索、筛选、返回、更多、回复、切换、选中态 | 中性图标、细线或淡主色；仅选中/聚焦时强化 |
| L5 元数据 | 时间、账号号、数量、附注、次级说明 | 较小字号、次级墨色、常规字重；必须可读 |

L1 仅在真实异常出现时占据视觉注意力。主内容通常占最大的面积，L2 只是最明显的操作控件，而不是整个页面的最大视觉元素。

**H-03 MUST**：同一局部操作组只有一个主操作；多个独立上下文可各自有主操作（例如分栏中的发送和另一栏的表单保存）。不可用多个大面积实色按钮表达同等优先级。默认使用主操作、次操作、低权重操作、危险操作四种角色。

**H-04 MUST**：常规状态不要反复高亮。在线、同步正常、已关注、已发送等已稳定状态可以是安静的文本、图标或小型状态点；仅在它影响用户下一步操作时提升权重。在线 ≠ 未读 ≠ 待处理 ≠ 已确认，视觉和数据语义都必须区分。

**H-05 MUST**：每个颜色、容器、边框、加粗和图标都必须能说明其作用。若移除某种强调后信息和交互同样清晰，优先移除该强调。禁止为了填空而增加 UI。

**H-06 SHOULD**：长时间阅读区域减少固定界面元素，允许内容自然滚动；在关键输入/操作需要持续可达时才固定其位置。避免多层固定标题栏、重复同一个页面名或多个悬浮工具条占据空间。


## Shapes

### 6. 形状、边界与容器

#### 6.1 圆角及层级

保留现有 `AppRadius` 的品牌、字段、按钮、卡片和面板语义；增加小组件和媒体所需的少量角色。不是要求全部变小或全部变圆。

| 角色 | 默认圆角（dp） | 规则 |
| --- | ---: | --- |
| micro | 6 | 小标签、短引用块、代码内局部装饰 |
| compact | 8 | 紧凑选择状态、小型容器 |
| media / compact field | 12 | 图片缩略图、紧凑组件边界；可复用既有媒体裁切规则 |
| brand / field | 14 | 现有品牌容器、常规输入框 |
| button | 16 | 主/次常规按钮 |
| bubble | 18 | 普通聊天气泡，保留既有批准形态与分组逻辑 |
| card | 20 | 真正独立的图文内容单元 |
| panel | 28 | 独立弹层、面板的适用边角；全边贴屏面板不必四边圆角 |
| circle / capsule | 按尺寸 | 头像、圆形图标按钮、状态点、真正的未读胶囊 |

**S-01 MUST**：不使用一个通用 `Card` 包裹所有信息。列表行默认平面；连续文字靠层级和间距分组；仅独立内容对象（说说、引用、媒体、确认面板等）有理由形成容器。卡片内的内容优先平面呈现，不出现卡片→卡片→卡片式装饰嵌套。

**S-02 MUST**：普通边框最多 1 dp，焦点/明确选中边界允许 2 dp，现有已批准的特殊选中标记可保留。不要同时为普通卡片使用厚描边、阴影、背景变色和第二层装饰边框。页面根、全高分栏、贴边导航、滚动列表不套外部大圆角卡片。

**S-03 MUST**：容器圆角必须与其角色一致，不能为了风格随机使用 20、23、32 或 999；内层若需要裁切，遵循边界形状及内容安全，不能因圆角遮挡图片、焦点环或文字。媒体展示按既有产品约束保留顺序与原始比例，允许缩略裁切但原图可达。

**S-04 SHOULD**：默认平面边界；弹窗、菜单、浮层才允许轻微阴影，例如黑色 8–12% 透明度、模糊 12–20 dp、纵向偏移 4–8 dp 的单层阴影。不得新增常驻强投影、内凹阴影、辉光。既有短暂消息定位高亮属于有实际功能的例外，宜保持范围小、随状态结束。


## Motion & Micro-interaction

YAML `motion` 使用官方 duration/delay/timingFunction 结构，`delay: 0ms` 表示交互过渡不人为延迟，不改变平台长按、tooltip 阈值或真实异步反馈的既有语义。`navigationIndicator` 专门保留 M-13 的 200ms `navOut`（既有纸页导航曲线）；新增 `instant`、`frequentState`、`peerSwap`、`tooltipEnter`、`onScreenMorph` 等语义令牌，不为每个组件另造曲线。普通进入和退出采用 `out`，底部面板采用 `drawer`；保留既有分栏、导航曲线及 v1.2 建议的媒体几何曲线。曲线通过 Flutter `Cubic` / `Curves.linear` 映射；阻尼弹簧和幅度以 §8.3 的完整规则为准，不伪装为 CSS easing。

### 8.2 动效设计语言：Quiet Motion（轻快、连续、可打断）

BB 的「静谧」是视觉克制，而不是交互迟钝。静止时界面应该安静；操作发生时应该立即给出可感知反馈，并通过连续的变化说明刚才发生了什么。动效是全局设计系统的一等资产，与颜色、排版、间距同等重要。不得只实现静态截图，也不得将每个可见元素任意加动画。下文提供的是跨模块通用的**目标交互基线**，不是对现有动画的实测结论，也不授权新功能、系统级手势或业务行为变更。

**M-01 MUST · 手感优先**：点按、键盘确认、开始拖动、滚轮和触摸滑动等有效输入，必须在下一可呈现帧开始显示相应视觉响应，不设人为等待时间。长按只等待平台认可的长按识别阈值；按下态仍立即出现。业务提交、路由决定和动画运行并行，不能 `await` 一段纯视觉动画再发出已经确定的请求。网络等待与动画耗时是两回事；不把固定延迟、强制等待动画结束或伪造成功当成顺滑。

**M-02 MUST · 连续性**：同一对象在不同状态和界面中的位置、尺寸、内容和身份尽量连续。同一消息由 pending 转为已确认时保持对象身份；同一缩略图打开媒体查看器时优先建立几何连续性；同一选中块沿导航移动。避免两个完全不相关的元素重叠、先清空页面再显示新页面、突然重置滚动位置、反复播放入场。只有动作有实际空间关系时才使用共享元素或几何过渡。

**M-03 MUST · 可打断、可反向**：视觉过渡必须允许合法的下一次操作；连续点击、返回、快速切换、重新展开、反向滑动时，从当前呈现的值重新定向，而不是排队播放旧动画、跳回起点或等动画结束。只有真实的提交防重、权限、安全门控和平台路由互斥可以阻止操作；不得用动画锁代替业务锁。被移除的控件不能残留可点击区域，未激活的旧页面不能抢走焦点或触发读取。

**M-04 MUST · 动静比例**：稳定的消息、正文、列表与头像不自行运动；有操作的控件、变化的对象与必要的上下文过渡才运动。相同语义使用相同方向、时间、曲线和状态表达。一个操作只建立一条主要运动路径，其余相关元素以轻微透明度/颜色变化辅助；不叠加旋转、跳动、模糊、弹簧和缩放制造“高级感”。严格区分手势驱动的直接操控、时间驱动的状态过渡和真实异步进度。

### 8.3 Motion Tokens：时间、曲线、幅度

所有时间单位为 ms；位移为逻辑 dp；scale 为比例，1.0 为原尺寸；透明度为 0–1。以下为新的默认设计决策，允许经验证的既有专项契约保留并记录原因。令牌名称仅为接口示意，应迁移到已有设计系统，不要求新建并行架构。

| Token | 默认时长 | 曲线角色 | 用途 |
| --- | ---: | --- | --- |
| `pressIn` | 70 | `out` | 按下时立即起动，强调触点 |
| `pressOut` | 120 | `out` | 松开/取消后自然复原 |
| `micro` | 120 | `out` | 图标填充、短状态反馈、计数变化 |
| `state` | 160 | `standard` | 普通状态变化；高频场景优先 `frequentState` 或立即更新 |
| `local` | 200 | `standard` | 有实际空间关系的局部展开、相邻元素让位（非默认高频操作） |
| `routeEnter` / `routeExit` | 260 / 220 | `out` / `out` | 偶发层级子页的前进、后退；高频会话切换按 M-36 减量 |
| `popoverEnter` / `popoverExit` | 180 / 140 | `out` / `out` | 偶发锚定菜单、小浮层；连续工具提示按 M-40 |
| `dialogEnter` / `dialogExit` | 240 / 200 | `out` / `out` | 模态对话框及遮罩 |
| `sheetEnter` / `sheetExit` | 280 / 220 | `drawer` / `drawer` | 底部面板的非手势开闭；直接拖动/释放遵循 M-26、M-41 |
| `sharedMedia` / `sharedMediaExit` | 280 / 240 | `standard` | 缩略图与全屏媒体的几何变化 |
| `layoutMajor` | 360 | `standard` | 已批准的复杂分栏联动、全宽展开 |
| `reducedFade` | 80 | `linear` | 减弱动效模式下必要的短透明度替代 |
| `navigationIndicator` | 200 | `navOut` | 已批准纸页导航选中块，内容不随之等待 |
| `instant` | 0 | `linear` | 键盘高频动作、数据真实性、无动效选择 |
| `frequentState` | 100 | `out` | 高频状态层、短色层变化，必要时直接更新 |
| `peerSwap` | 120 | `out` | 同级内容有必要的短透明度衔接，禁止伪造层级 |
| `tooltipEnter` | 125 | `out` | 首个 tooltip 的可选显示过渡；连续移过相邻工具时立即切换 |
| `onScreenMorph` | 200 | `inOut` | 偶发、需要保持对象身份的屏内几何变形；不用于按压或首次反馈 |

| Curve token | Cubic Bézier / 定义 | 适用情况 |
| --- | --- | --- |
| `standard` | `(0.2, 0.0, 0.0, 1.0)` | 有明确起终点的常规位置/大小/状态变化 |
| `out` | `(0.23, 1, 0.32, 1)` | 快速起动的常规进入、退出及反馈；v1.3 默认 |
| `navOut` | `(0.2, 0.8, 0.2, 1)` | 保留已批准纸页导航专用曲线 |
| `inOut` | `(0.77, 0, 0.175, 1)` | 偶发的屏内几何 morph；不用于需要即时起动的反馈 |
| `drawer` | `(0.32, 0.72, 0, 1)` | 非手势驱动的面板进出、遮罩联动 |
| `linear` | 线性 | 直接手势映射、真实进度、必要淡入淡出；不是所有转场的默认 |
| `springSettle` | mass=1, stiffness=360, damping=36（接近临界阻尼） | 可拖动对象释放、取消返回和惯性衔接；仅用于确有物理连续性的场景 |

**M-05 MUST · 时间预算**：微交互正常在 70–160ms 内结束；局部切换通常 200ms；普通转场 220–280ms；复杂空间布局通常不超过 360ms。上述均是目标时长而非强制等待。与距离相关的物理释放可由实际速度决定；不得硬截断在中间值，亦不得无限缓慢拖尾。加载、真实进度、阅读定位滚动、系统动画和已批准特殊交互不受普通时长上限机械限制。普通交互不人为编排超过两阶段的串行入场。高频操作以 M-36 的频率门控为先；普通非特殊动效不得超过 300ms，360ms 仅保留既有批准的复杂布局联动等有证据的例外。

**M-06 MUST · 幅度约束**：普通状态变化不改变控件布局尺寸。小图标或独立按钮允许视觉缩放至 `0.97–0.99`，以自身中心为原点；可点击区域保持不变。带长文字的列表行、输入框、正文和聊天气泡不整体缩小。普通局部出现位移 4–8 dp，短子页过渡 16–24 dp，模态对话框位移 6–8 dp 或 scale `0.98→1.0`（二选一为默认）。避免常规状态过度放大；共享元素、整页手势、真实分栏几何与底部面板沿其实际空间移动，是明确的例外。动画结束必须精确落到目标值，不留残余变换。

**M-07 MUST · 曲线使用**：优先使用共享曲线，而非每个 Widget 发明参数。进入需快速可感知、结束柔和；退出应干净，不留下长尾。手指直接控制期间不对每次位置更新再套 easing，释放时保留当前位移及适当方向速度；spring 默认不追求可见反弹，目标是连续归位。若平台原生物理或既有专项交互更适合，使用其原有物理行为。严禁对所有按键套弹簧、每个进度套 bounce 或为缩放强行重算业务布局。常规非手势进入与退出均使用共享强缓出 `out`（面板用 `drawer`）；禁止新增纯 `ease-in` 作为普通交互默认曲线。既有原生路由、已批准的特殊动画或实测更合适的例外按 G-05 记录，不机械全局替换。

### 8.4 高频微交互：按钮、状态、输入、选择

**M-08 MUST · 点按反馈**：按下开始时立即呈现稳定的局部状态层（建议基于当前内容色，浅色背景约 8–12% 不透明度；具体需保证文字对比度），必要时图标/小按钮轻缩放。抬起或取消后以 `pressOut` 恢复，移出有效区域按平台规则取消。使用有裁切边界的 Material ink/state layer 或等效语义组件，既有 `InkSparkle` 等效果若造成过于强烈的粒子/光泽，优先收敛为简单、短暂的局部反馈。避免大面积整行闪色和按下后整页移动。键盘触发同样有反馈；触摸取消不执行点击。独立按钮若需缩放，默认 0.97，触点命中范围不变；键盘触发只显示即刻状态、焦点或结果，不额外播放按压缩放。

**M-09 MUST · Hover / Focus / Selected**：鼠标 hover 用 120–160ms 中性浅色层/边界过渡，不使行高、图标或文字位置跳变；退出不留高亮。键盘 focus ring 必须在获取焦点时立即可见，允许色层柔和过渡，不允许焦点轮廓从不可见慢慢长出。Selected 是持续状态而非瞬时 pressed；选中块与徽标均保留非颜色表达。快速跨多个列表项 hover 不启动长动画队列。触摸环境不得保留模拟 hover 造成粘滞状态。

**M-10 MUST · 选项、开关、互动**：已有开关、勾选、筛选、标签等交互采用 120–200ms 色层、图标或选中指示器插值，不改变相邻元素位置。点赞、收藏等已存在的可切换互动用图标轮廓/填充交叉过渡；可选一次 `1.0→1.05→1.0`（总计 160ms）轻反馈，仅针对主动点击且不影响布局。不使用彩带、爆炸、粒子、持续脉动。计数变化与真实状态/乐观更新规则同步；撤销、快速连点、请求失败后可无缝回到正确状态。不得为了视觉动画新增未实现功能或扩大乐观更新权限。

**M-11 MUST · 文本输入和发送控件**：光标、输入、选区、IME 候选和组合文本由真实输入状态驱动，不能为动画延后字符呈现、逐字符重播或重新创建编辑器。输入框边界/焦点变化使用 `state`；发送按钮从不可执行到可执行可做 120ms 色层变化（保持尺寸和位置），不能等待动画才启用。多行输入高度只在实际新增/移除行时平滑调整（120–160ms），尽量保持末尾光标可见；连续输入时跟随最新目标，不逐字启动高度动画；若动画会影响 IME/滚动正确性，立即按实际高度布局。引用栏、附件预览及草稿提示进入/退出使用 160–200ms 高度+透明度过渡，须与输入区、记录区一起协调，禁止遮挡输入、丢草稿或改变附件次序。

**M-12 SHOULD · 触觉反馈**：在支持触觉的设备上，对已存在且具有明确语义的操作（例如滑动回复跨过提交阈值、主动选择完成）可使用一次轻量平台触觉。不能每次滚动、每个按键、每条收到消息都震动；遵守平台与用户设置，无触觉的设备正常降级。触觉不是唯一反馈，不得把网络发送成功的触感提前到未确认状态。不得新增强制通知、声音或震动策略。

### 8.5 导航、转场、浮层与多窗口

**M-13 MUST · 顶层导航**：现有纸页式底栏/导航轨的选中块在目的地之间连续滑动，沿实际轴移动，默认 200ms `navOut`，复用已存在的导航几何、图标选中态和页面状态。内容区域在可见目标准备好时直接切换；仅确需缓解闪变时用 120ms `peerSwap` 短淡化，键盘触发默认立即切换；顶层 tab 不模拟层层页面堆栈，不做整页从远处滑来或上下反复跳动。固定导航、全局通知、头像等共享部件不重复入场。快速切换从当前选中块位置重新定向，只有真实活动目的地可以接收语义焦点与业务显示确认。极高频或键盘触发时选中指示器也默认即时更新；若已批准的导航契约要求保留联动则记录例外，且不得阻塞内容切换。

**M-14 MUST · 子页前进/返回**：例如移动端从会话列表进入聊天、从空间进入说说详情、进入个人资料或设置，使用方向一致的层级转场：前进时新内容从尾侧轻移 16–24 dp 至原位并淡入，退出时反向退出，父视图保持稳定或最多 4–8 dp 反向让位；默认 260/220ms。使用原生平台路由手势或已批准转场时保留其约定，方向适配系统文字方向/平台约定。返回必须恢复原选择和滚动，不能像重新加载；输入区、导航和内容不使用相互无关的延迟。支持平台预测返回/交互式返回时，进度应由真实手势控制，取消恢复原页；不得伪造、劫持系统返回或自行增加与现有路由冲突的手势。会话频繁往返时，已有原生/批准的层级导航保持正确；新增长距离、自定义入场或每次重复播放的装饰过渡禁止。用户通过键盘快捷键进行高频跳转时内容立即呈现。

**M-15 MUST · 桌面分栏与折叠**：主从栏中切换对象优先保留外壳、列表选中位置、滚动及标题栏几何；内容区域优先即时替换，确需缓解闪变时采用 120ms 短淡化；同级会话切换不平移整页，不让整个桌面窗口重新入场。打开/关闭次级面板时用共享动画进度控制边界、相邻栏宽、手柄与导航，避免两个独立 controller 造成时序错位。延续现有 ChatWorkspace 360ms 联动与全宽边界、物理铰链判定和手柄约束。真实窗口缩放/旋转/折叠是外部输入，不用长时 `AnimatedContainer` 追赶每一个尺寸；按实际约束布局，停止或切换形态时只做必要的短过渡。不能用动画跨过不可交互铰链。

**M-16 MUST · 锚定菜单与工具提示**：桌面右键菜单、更多菜单、附件菜单等从真实触发区域展开，锚点靠近按钮且按可用空间翻转/避让。180ms `out` 进入，140ms `out` 退出，允许以真实触发锚点为变换原点的 `0.97→1.0` 或 4–6 dp 轻移配合透明度，不从远处飞来。触发时焦点与键盘导航立即按正确契约可用；关闭后焦点回到触发对象（仍存在时）。鼠标 tooltip 可使用平台常规 hover 停留阈值，首次显示可用 125ms `tooltipEnter`；同一工具栏连续浏览按 M-40，不能延迟点击，也不能替代必要文字和触摸入口。

**M-17 MUST · 对话框与底部面板**：模态对话框默认 240ms 进入、200ms 退出，内容微缩放或轻移、遮罩同步淡入/淡出，遮罩最大不透明度建议 0.32–0.40（按现有权限提示、可读性与平台需求调整）。底部面板默认 280/220ms，自实际底边滑入/退出，遮罩和面板位移共享进度；触摸拖动关闭仅在既有可关闭规则允许时使用。始终保留焦点隔离、Esc/系统返回、关闭条件与危险操作的确认规则。取消动画不等于取消已提交操作，关闭不可丢失未保存输入或绕过确认；浮层退出后不得残留不可见 hit-test 区域。对话框使用中心原点，锚定浮层使用触发点原点，不混用；由按钮关闭的底部面板不增加反弹，手势释放遵循 M-41。

**M-18 MUST · 共享元素与媒体**：已有媒体查看交互中，尽量让缩略图从原始裁切位置自然过渡到适配全屏的媒体位置、背景遮罩同步变化，默认 280ms；返回 240ms，目标仍在屏内且有效时回到来源。图片内容、裁切、角半径和位置连续，原图未准备好时保留同一缩略图，不先显示空白再弹出大图；加载完成仅局部 100–160ms 交叉淡化，不变更用户已选择的缩放/位置。若来源已离屏、删除、权限失效、跨窗口或布局不可匹配，安全地淡出/淡入而非滚动列表找锚点或显示已删旧内容。稳定且命名空间隔离的 Hero 标识（会话/说说+附件身份+实际来源）避免重复冲突；不对所有头像和所有图片无差别强制 Hero。现有图片切换/缩放手势保持连续与平台语义。

### 8.6 聊天、空间与通知中的动态连续性

**M-19 MUST · 新消息与发送确认**：只有首次进入当前活动记录区且真实发生的新消息才有资格播放一次局部进入（偶发时 120–160ms，opacity `0.85→1`，垂直位移最多 4–6 dp）。高频收发或连续消息批次直接呈现或只用 70–100ms 局部状态反馈，禁止逐条等待、逐条级联；以 M-36 的频率门控为准。自己发送的消息可在有可靠起止位置时使用输入区域到新气泡的短几何衔接；不具备安全锚点、长 Markdown/多媒体或多个消息并发时使用普通局部进入即可。文本、头像、引用及媒体保持整体关系，不逐项飞入；历史分页、缓存恢复、切换会话、重建/重连、滚回屏内、resize 均不能让旧消息重新入场。发送中→成功、待确认→已确认尽可能复用稳定消息元素与原有操作身份，通过立即更新或 100–120ms 局部状态替换实现，不销毁重建气泡或重复插入。发送状态真实，不能显示不存在的已读/已送达双勾、虚构 Agent 正在输入等信息。

**M-20 MUST · 聊天滚动**：新消息到达且用户在跟随末尾时，协调气泡插入、布局与末尾锚定，短距离可使用 180–200ms 平滑滚动；距离很大时直接恢复有效锚点或使用现有滚动机制，不播放数秒跨越历史的滚动。若用户已离开末尾阅读旧消息，不抢滚动、不强制跳底；沿用现有新消息提示与返回机制。追加/补齐历史时保持同一可见消息的相对视口位置，禁止先跳到顶部再跳回来；图片尺寸变化、回复定位、键盘变化时同样保护锚点。滚动过程中手势接管优先于自动滚动，用户主动滑动立即停止竞争动画。任何已读、浏览、确认语义仍由既有逻辑判定，不能用滑过位置或动画完成回调替代。

**M-21 MUST · 会话列表与通知更新**：实时摘要、未读数和在线状态变化使用原位 120–160ms 短色层/文本变化；列表按既有顺序需要重排时，使用稳定 item key；仅在低频、用户能获益的情况下，让原本可见且确实改变位置的条目以 160–200ms 局部让位，高频重排直接更新并保持锚点。避免对整个列表执行淡入、每行级联入场、整页闪烁。用户主动滚动时优先稳定视口；大量重排、分页、重新登录、切换账号或筛选时允许直接布局到正确结果并保留合法锚点，不为了动画改变数据排序。通知被处理与被查看的真实差异持续清楚；通知状态的更新不能引发隐式确认。

**M-22 MUST · 滑动回复、定位与上下文操作**：既有滑动回复中气泡跟手，回复指示器随实际位移渐显；不得随意修改仓库中已批准的阈值、限位与提交逻辑（当前源码有 56 dp 提交阈值、40 dp 视觉位移上限等，实际规则按组件契约）。达到阈值只提供一次可选轻反馈；反向移动时取消视觉预备状态，释放后自然归位并只触发已认可的动作。引用跳转与通知定位使用真实目标，短距离滚动可平滑，远距离先定位再进行短局部高亮；保留已批准的高亮语义与定位清除条件，禁止重复脉冲。右键/长按操作菜单必须和消息来源建立空间联系，触摸取消不得误触复制、回复等业务动作。

**M-23 MUST · 空间动态与内容展开**：正文折叠/展开、评论/回复展开、引用等既有交互，默认 180–220ms 高度过渡，扩展区域从实际内容位置展开，并同步调整相邻对象位置；正文不做逐行淡入或重新排版闪烁。若文本行数巨大或动态测量会影响滚动，直接展示并保持阅读锚点优先。发布后、新动态提示、刷新与追加内容遵守时间倒序、草稿持久化及已批准的刷新行为；不在用户阅读时突然插入抢占当前区域。点赞计数和互动状态局部更新，不把作者的内容卡重新创建。删除生效时立即遵守内容/权限约束；不为退出动画在画面继续保留已无权显示的正文和媒体，可对安全的占位几何做短收起。

**M-24 MUST · 编辑、提交与失败恢复**：真实发送/发布/保存开始后立即展示真实 pending 状态，并保留可用输入或既有草稿。按钮 loading 变化尽量在原尺寸内替换图标/标签，避免横向跳动；短任务不强制展示完整加载动画。成功只有收到真实业务确认才表现，失败应保留明确反馈与重试路径；输入失败不可自动清空、重试不可因动画结束重新提交。进度回执、发布成功、权限拒绝等消息按当前正确对象关联。异步返回时如果用户已切换目标、账号、服务器，动画和旧数据不能泄漏到新上下文。

### 8.7 滚动、手势、键盘与加载

**M-25 MUST · 滚动体验**：使用平台合适的滚动物理、惯性、滚轮/触控板和滚动条策略，延续现有专项媒体手势与 Flutter gesture arena 机制。触摸拖动一对一跟随，不为每个采样套动画或增加人为滑动阻力；触摸释放、惯性中再次触摸、反向滚轮、滚动条拖动立即接管。不可任意为所有平台替换系统 overscroll、嵌套滚动或惯性；纵向消息流与横向图片/代码滚动应正确竞争，不能轻微斜滑就误触业务动作。滚动条出现/隐藏只做轻微不透明度变化，不改变内容宽度，桌面有可拖动和键盘可达的实际滚动能力。

**M-26 MUST · 可直接操控对象**：已有可拖动分隔线、图片排序、媒体缩放、滑动面板等，在手势开始时记录真实起始几何；拖动中持续呈现最新输入，释放后根据合法目标和速度进行无跳变衔接。默认可采用 `springSettle` 或合适平台物理，未达到阈值时自然返回。边界、铰链、最小面板宽、有效拖放范围和手势取消均优先于动画。支持既有非拖拽替代操作（按钮/键盘），不增加隐藏的唯一手势入口。多指手势、pointer cancel、窗口失焦、组件卸载后正确终止；不残留缩放、偏移、控制权或异步回调。采用 M-41 的跟踪/释放两阶段规则；不在已批准的限位、阈值或系统手势外增加弹性。

**M-27 MUST · 键盘与输入区**：移动端输入法弹出/收起时使用真实 `viewInsets` 与平台动画进度（可用时），让底部输入区和记录视口共享同一几何变化；不能在每次 IME inset 更新上叠加另一段 200ms 动画造成追赶、二次弹跳或遮挡。系统未提供可靠同步进度时，优先直接随实际 inset 布局；只对稳定目标和确有必要的独立内容做短过渡。候选栏、语音/手写键盘、横屏、外接键盘与高度变化都保持光标和发送入口可达。对话底部跟随与浏览历史时的锚点策略不同，不能每次键盘弹出都强制跳底。Esc、返回、焦点移动按既有语义执行。

**M-28 MUST · 加载与进度**：首次无内容时可用稳定结构的占位；短于约 150ms 的请求不必额外显示 spinner 以减少闪烁，但真实操作反馈必须即时，较长任务不得隐藏 pending。已有内容刷新保留内容和滚动，禁止每次请求都先清空列表。骨架静态优先；如必须使用低干扰 shimmer，只允许在真实加载期间、非减弱动效模式且当前可见，使用统一 1200–1600ms 慢周期及极低对比色；不对整屏多个区块各自闪烁。可测进度显示真实数值，未知进度使用有限区域的平台不定进度控件。完成时仅用短淡化替换占位；不人为延长加载，不用动画制造虚假百分比。持续离线/失败显示稳定文字与恢复入口，不无限旋转掩盖终态。持续动效必须表示真实进行中的有限任务；无真实进度时优先静态提示，不做持久装饰性 shimmer。

**M-29 MUST · 内容尺寸变化与错误提示**：媒体预留已知宽高比，图片解码、延迟字体、长内容加载尽量避免相邻内容突然重排。状态条、snackbar、局部提示等进入可用 160–220ms 的短平移/淡入，退出 120–160ms；必要的错误文字应立即可辨认。关键操作错误不得靠自动消失的 toast、震动或摇晃独立传达；禁止整页 shake。相同事件聚合/替换提示以避免多条堆叠；不因为动画使真实风险被遮住。

### 8.8 无障碍、工程机制与性能约束

**M-30 MUST · 减弱动效**：读取 Flutter/平台可用的系统减弱动效设置（如 `MediaQuery.disableAnimationsOf(context)`，根据现有 SDK 兼容性处理），统一提供减弱动效策略。禁用普通几何位移、scale、spring、共享元素、级联、shimmer 与装饰性持续动画；状态即刻更新或在平台允许时用 `reducedFade` 替代。直接操控时仍实时跟手，释放后立即落到合法目标或遵循必要系统行为。加载真实状态使用可理解的静态提示或系统允许的进度方式；不能禁用动画后丢失成功、错误、焦点或操作结果。运行时设置改变需使已开始的非必要动画安全收束。

**M-31 MUST · 单一动效实现入口**：在已有 `AppColors` / `AppSpacing` / `AppRadius` / `buildAppTheme()` 的设计系统结构上新增共享 `AppMotion` 或等价的语义角色；集中定义 duration、curve、位移、spring、reduced-motion 策略，以及可复用的交互状态/路由过渡组件。跨模块优先复用现有 `home_navigation.dart`、`chat_workspace.dart`、`message_bubble.dart`、`chat_composer.dart` 和媒体组件中有效机制，不能另造一套竞争导航、滚动或业务状态机。共享过渡可通过现有 `PageTransitionsTheme` / `PageRoute`、`AnimatedSwitcher`、`TweenAnimationBuilder`、`AnimatedBuilder`、`AnimationController`、`Hero`、`SpringSimulation` 等适用 Flutter 机制实现，具体选型由实现 Agent 依据现有代码和 SDK 决定；不为本规范安装动画插件或新运行时依赖。既有专项时长和曲线经核对后集中映射，不盲目全仓替换 duration。

**M-32 MUST · 动画身份与生命周期**：短状态变化优先使用局部隐式动画；需要交互式进度、反向或跨面板同步时使用共享显式 controller/统一进度，保持源值、目标值与视觉 identity 一致。列表项使用稳定业务 ID 或现有 pending 对应 identity，切忌用随机 key 或 index 导致重播。组件离屏、隐藏、路由 inactive、窗口最小化、应用后台时停止不必要 ticker（如合理使用 `TickerMode`）；可恢复/释放资源，dispose controller/listener，防止已卸载 widget 收到旧回调。动画仅负责展示，不是业务事实来源；不要依赖 `onEnd` 作为发送、已读、访问、发布、权限判断或网络重试的唯一触发条件。交叉淡化的旧内容若失效应立即脱离可访问树和命中测试；权限撤销时不得为了过渡保留旧内容像素。

**M-33 MUST · 性能优先级**：目标是在真实支持设备刷新率下稳定响应，不能以截图效果或单纯 FPS 均值宣称流畅。60Hz 每帧预算约 16.67ms，90Hz 约 11.11ms，120Hz 约 8.33ms；UI build 与 raster 分别以当时刷新率的帧预算评估（两阶段可流水并行，不能简单相加判定掉帧）。常见微交互应尽量只重绘/更新必要子树，优先变换/绘制层而非全局 layout；必须改变真实几何的动效只重排相关区域。避免每帧构建整个消息/动态列表、Markdown 重新解析、全量图片解码、昂贵 blur/saveLayer、跨屏 Opacity 合成、无界离屏缓存；使用合适的缓存、局部 `RepaintBoundary`、预计算和稳定子组件，但不盲目增加合成层。慢设备优先降低位移/阴影/复杂过渡，而非延迟输入、改错业务状态或牺牲可读性。Flutter 的 Transform/Opacity 也不保证零 raster 成本；必须按 M-43 测量实际 build/layout/paint/raster，而非照搬 Web compositor 假设。

**M-34 MUST · 性能验证基线**：在可运行的目标设备/profile 构建上采集代表性连续操作（至少包括快速会话切换、连续消息插入、长列表滚动、键盘多行输入、媒体进入退出、分栏展开收起）。预热后每类至少 3 轮，报告设备、刷新率、分辨率/DPR、运行模式、样本帧数、UI/raster p50/p95、超预算帧数/占比和最长卡顿；记录动作起止与实际可见反馈。初始建议目标：两个阶段各自 p95 不超过对应刷新率预算，分别报告超预算比例，并用可取得的呈现/卡顿指标单独评价实际掉帧；若未达目标定位根因并给出降级或修复，不能靠降低刷新率或忽略长尾伪造通过。无真实设备时只能报告相应测试环境结果，不做全平台性能保证。Flutter DevTools / FrameTiming 与屏幕录制可以互补，录屏自身的性能干扰需记录；debug/模拟器不作为实机 profile 性能证明。

**M-35 MUST · 动效验收与回归**：动效不是可随意省略的抛光项。新建或迁移的适用组件必须实现上述对应规则，至少验证 normal→pressed→release/cancel、连续切换、中途反向、窗口/输入方式变化及 reduced motion 等真实操作序列。静态截图仅用于首尾和布局，不能证明节奏/可打断性；需至少提供真实可运行界面的短录屏或能够直接观察动态效果的证据（未运行则明确 `MOTION_NOT_REVIEWED`），结合可控时钟 widget/integration 测试验证起始、中间、终态与中断后状态。测试应覆盖业务不重复触发、输入/焦点/锚点不丢、动画结束没有不可见拦截和后台 ticker。自动化不得只 `pumpAndSettle()` 验证最终截图；至少关键过渡采样初始帧、约 50% 进度、终态，并在中间进度发起相反/替代操作。无限加载/平台物理场景使用有界 pump 或明确稳定条件。设计 Agent 给出预期运动路径，QA 实际观察并记录时长、方向、稳定性、异常及未测项。

### 8.9 Design Engineering：动效必要性、编排、物理感与工程纪律（v1.3）

这部分吸收 Emil 的方法，而非将 Web/React/Expo 的实现代码移植进 Flutter。**增加细节反馈，不增加感知等待**是目标。动画做得多不是成绩；该发生的运动有连续性、该瞬时发生的反馈不等待，才是 Quiet Motion 的手感。M-36～M-45 与上文共同执行；M-36 的频率/目的门控优先于一般动效默认值，但不能取消已有批准的功能性、手势驱动或无障碍反馈。

**M-36 MUST · 先判断必要性，再选择动效**：每项新增或调整的动画必须在设计记录中标注触发方式、典型会话中的频率、实际目的、受影响对象、是否需要连续性及是否有静态等价方案。合法目的只有：即时反馈、空间一致性、状态说明、消除有害突变、必要解释、低频愉悦。不能以“高级感”“显得流畅”单独立项。按预期高频使用而非演示中的低频判断；阈值是设计分类基线，不要求新增用户行为跟踪。已有产品要求的系统交互、真实进度、手势跟手不因高频而禁用。

| 使用频率 / 触发 | 默认运动预算 | BB 中的例子 |
| --- | --- | --- |
| 极高频（约 100+ 次/日）或高频键盘快捷键 | 0ms 装饰过渡；即时改变状态；真实按压/焦点、原生输入及滚动物理保留 | 输入字符、焦点跳转、键盘选会话、连续发送、计数刷新 |
| 高频（每日数十次或一轮使用中反复触发） | 70–150ms 的局部反馈，或直接更新；无级联、整页重放或装饰性位移 | 列表选择、按钮、标签、点赞、普通会话切换 |
| 偶发 | 150–280ms，依据真实空间关系；特殊布局按既有批准值 | 详情、菜单、对话框、媒体打开 |
| 低频/首次 | 仍以克制为默认；可提出一次性、非阻塞的额外表达，须有产品意义 | 已存在的首次使用引导、明确的完成反馈；不授权新增引导/庆祝功能 |

频率不确定时选择较克制一档，记录判断。若删掉动画反而造成位置突变、失焦、误触或读者丢失上下文，保留最小必要过渡并解释。对于真实直接操控，频率门控只约束附加装饰，不禁止跟手和释放物理。

**M-37 MUST · 运动选型与即时起动**：顺序为必要性→目的→现有组件/平台能力→变化属性→时间与曲线/物理→中断和退出→减弱动效→测试。状态的业务值在可执行时立即变更，视觉表现追踪该值；禁止先播放出场后才执行已确认操作。默认使用 §8.3 语义令牌，不为每个 Widget 创建新的 cubic；动画前不增加 delay。按压采用状态层/小幅缩放，锚定浮层采用真实原点与轻微 scale 或位移，普通进入/退出采用 `out`；两端都需可见、确有空间关系的 morph 才考虑 `inOut`。现有原生过渡优先于自造复制品。禁止从 `scale(0)` 产生普通控件、默认弹性 overshoot、无目的旋转或将整屏长文作为缩放对象。消失方向与出现方向一致；对于反向导航由实际栈方向定义。退出时不必等完整时长才可切换合法焦点/状态。

**M-38 MUST · 编排角色（Choreography）**：每个多元素转场先标注 `Lead`（唯一主导运动，如面板/新详情）、`Support`（必要辅助，如遮罩、相邻边界）、`Decoration`（通常静止或仅淡化）、`Static`（保持稳定，如内容、导航外壳）。默认只移动主导容器，子项已处在正确布局；相关的辅助量使用同一 progress 或同一几何求解并行驱动。打开抽屉时面板与遮罩一起开始；分栏改变时边界、手柄和可用宽度共享时间轴。禁止父容器入场后又逐个子项入场；除非阅读顺序或因果必须表达，否则禁止串行。高频列表、菜单、聊天消息、tab、键盘触发不得 stagger。低频且有意义的分组可在批准后采用 30–80ms 的非等间隔短错峰，全部在该动作总时间预算内完成，所有已显示且合法的操作可立即执行。设计说明中明确每一角色及不移动的对象；取消、快速反向时全组同步收束。

**M-39 MUST · 变形、内容替换与布局稳定**：同级视图切换不借用层级 push/pop 动画；保留公共标题、导航、工具栏、滚动容器和焦点。只有同一对象的真实形态变化才做 shared-element 或 morph。交叉淡化不能让两份正文、输入框或交互控件同时可见到难以读清或同时可操作；旧内容应退出命中和语义树，若失去权限即刻移除。几何动画使用旧/新布局及稳定 identity；媒体、头像预留已知尺寸，进度按钮保持原尺寸，列表重排保护可见锚点。允许直接重排是因为流畅首先是可控、稳定，而非每个变化都插值。

**M-40 MUST · 工具提示与连续点按细节**：鼠标首次悬停按平台认可的停留时间后显示 tooltip；同一工具组中用户连续移到相邻可用控件时复用已打开的提示状态，内容与锚点立即更新（不得每次重等阈值或重播入场）。离开整个组后恢复正常触发策略；键盘焦点按可访问性和平台契约，不因 hover 规则失去提示。只对实际鼠标/精细指针激活 hover；触摸不模拟持久 hover。连续按压、选中、取消等反馈从当前呈现值重定向，不累计历史动画；独立按钮可缩放 0.97–1.0，输入与长文本行用状态层即可。没有现成 tooltip/手势的页面不得因此凭空新增业务入口。

**M-41 MUST · 手势跟踪与速度连续**：直接操控分为 Track 与 Release 两阶段。Track：指针按住期间，被控几何按有效轴与真实位移 1:1 变化，不对每个采样启动 `animateTo`、Tween 或弹簧；只更新必要局部 `Listenable`/controller，不重建整棵消息树。在已批准允许弹性的边界，可采用约 0.2 的越界增量阻力作为建议起点；物理铰链、禁止越界和既有限位仍严格遵守。Release：捕获当前呈现位置及最后有效释放速度（logical dp/s）；用平台物理或 `SpringSimulation` 从该状态向合法目标收敛，不把速度错误当成 controller 的归一化值。若使用归一化进度，按实际行程与方向换算速度，防止除零。新设计的可滑动关闭/吸附交互若被明确批准，可同时考虑位移与同方向速度（距离候选 40–50% 行程，速度阈值通过手势实测确定），不是所有已有滑动的统一阈值。现有滑动回复 56/40 dp 等阈值与业务提交语义不改。反向、中途抓回、取消、多指、失焦时从当前几何接管；取消不得触发提交。默认无可见反弹；只有允许的物理释放可用很轻的边界回弹并经实测，不把 Web `bounce` 参数直接映射为 Flutter damping。遮罩、背景变化、指示器与拖动物使用同一实际 progress，避免速度和进度错位。按钮/键盘关闭不附加拖拽式回弹。

**M-42 MUST · 状态过渡机制与动画中断**：高频或可逆状态优先选择可重定向的 Flutter 隐式动画（确认其实际中断语义适用时）或局部显式 `AnimationController`。直接操控、复杂联动和物理释放使用单一可接管进度；不要用从固定起点重播的 `TweenSequence`/keyframe 作为通用实现。进入中再次关闭、退出中重新打开、快速切换目标、提交回执早于动效完成、手势中第二次接触等均需正确衔接；旧异步回调、旧目标及旧快照不能覆盖新状态。必要时使用 generation/identity 防止过期回调，但绝不能另建竞争业务状态机。若目标已经移除/不可见，安全结束当前过渡并更新真实状态。详见 M-03/M-32。

**M-43 MUST · Flutter 性能选择与根因验证**：先选择现有 Flutter 语义控件及最轻量机制；局部颜色/状态用合适隐式动画，局部可控 transform/fade 用 `AnimatedBuilder`（稳定 child）、`FadeTransition`、`SlideTransition` 等，真实尺寸改变才使用限定范围的 layout 动画；交互式手势用现有 gesture arena / `AnimationController` 与物理模拟；路由使用现有 Navigator/原生策略；同一媒体来源用稳定 Hero identity。CSS/WAAPI/Motion/Reanimated 的机制不作为 Flutter API 要求；Flutter 的 build/layout/paint/raster 与浏览器合成模型不同，`Opacity`、裁剪、重绘边界和 transform 均须看实际代价。若发现卡顿，至少区分 UI build/layout 过重、raster 合成/绘制、图片/字体首次处理、同步 IO/解析、无限 ticker 或状态竞态；使用 DevTools timeline / FrameTiming、帧预算及相同场景前后对照。优先根因修复，不靠增加全屏 blur、重复 RepaintBoundary、延长动画掩盖掉帧。保留 M-34 profile 统计要求，并补充慢速/中档支持设备上的 release/profile 验证；不可用时记录限制而非声称通过。无必要不安装新动画依赖。

**M-44 MUST · 动效机会与删除审计**：设计/审计 Agent 既找缺失反馈，也找应删除或缩短的运动。逐项记录代码位置、现状、目的、频率、受影响角色、建议 `ADD / KEEP / REDUCE / REMOVE / FIX`、令牌/机制、风险、所需证据。先审计共享组件与高频链路；优先解决阻塞反馈、跳变、失去跟手、不可中断、缺失的必要状态/空间衔接及掉帧，再考虑低频表现。审计阶段默认只输出独立可执行方案，不暗中实施业务变更；拒绝无目的候选并写理由。局部合规且可逆的实现仍按 G-03 授权执行。不要为了“覆盖动效清单”给每个元素添加运动。

**M-45 MUST · 动效评审阻断标准**：任何适用 MUST 不通过即不能认定该范围验收完成。以下为直接 `BLOCK` 条件：有效输入被动画人为延迟、极高频操作有无意义入场、同级 tab 模拟深度、单纯 `ease-in` 使反馈迟滞、普通控件从零缩放、锚定浮层从错误中心产生、关键转场不能中断、拖动落后或释放跳变、重复/串行编排阻塞、动画造成可修复的性能回归、无减弱动效策略、焦点/命中/权限/消息语义错误。实测缺失时标为 `PARTIAL` 或 `MOTION_NOT_REVIEWED`，不能声称 APPROVE。审查要指出 Before/After/Why、规则 ID、复现方式、证据位置及复核结果；优先删除不必要运动，其次修正时长/曲线、起点/速度、并行关系和性能，再做可选抛光。不得把外部 Skill 的通用审查阈值机械套到已批准的 BB 原生过渡。

**M-46 MUST · 低频对象原位聚焦与锚定变形菜单（`DEA-684` / `DEA-685` 批准基线，2026-12-08）**：面向单条独立内容/列表项的低频多步操作或敏感确认（批准适用于 BB 空间动态卡管理、聊天气泡上下文操作、会话列表行快捷管理、通知中心审批/待办卡与群成员/公告管理），统一采用「方案 A · 原位聚焦锚定浮层」：点击触发后背景以约 30% 暖墨半透明压暗（严禁全屏毛玻璃 `D-03`），当前对象原地微抬聚焦而不推挤列表；浮层锚定于触发入口并依据系统安全区（`SafeArea`）自动上下翻转（桌面端与窄屏移动端保持同一锚定形态，不另开底部 BottomSheet）；子面板（如切换选项、危险红二次确认）在同一锚定容器内就地连续变形（`local` 200ms / `popoverEnter` 180ms / `popoverExit` 140ms），操作结果徽章在原位柔和反馈。严禁菜单项逐项 stagger（`M-38`），全程支持 50% 中途打断反向（`M-03`）、键盘焦点闭环与 `Esc`/Android 返回键优先逐层关闭，减弱动态模式降级为 `reducedFade`（80ms）。极高频操作（发送、切会话、点赞、开关切换）按 `M-36` 严禁触发压暗聚焦。

### 8.10 动效的实施与批准边界

- 本章优先要求常用微交互、局部状态切换、现有导航/页面过渡、输入区与滚动连续性达到统一手感；不要为了完成动画清单新增本来不存在的按钮、点赞类型、手势、已读标记或页面。
- 局部可逆的状态层、短过渡、共享时间参数、按压反馈可在规范批准后直接实施；改变顶层导航路径、返回语义、滚动跟随策略、输入方式、共享元素的核心布局、业务触发条件或跨模块动画机制的重大重构，仍按 G-02/G-03 提交人类批准。性能/可访问性问题可即时降级表现，但必须记录理由，保留功能。
- 先审计现有实现，补缺而非堆叠。例如纸页导航已有 200ms cubic 过渡，ChatWorkspace 已有 360ms 联动、消息组件已有入场动画和滑动回复；把它们纳入统一策略，不重复创建第二个 controller 或再包一层同样的动画。
- 优先级：**即时反馈与可直接操控 > 状态和空间连续性 > 流畅的页面过渡 > 轻量表现细节**。如果动画让下一步更慢、让内容更难读或破坏用户的控制权，优化动画而不是要求用户适应它。


## Voice & Content Strategy

### 9. 交互真实性与内容边界

**B-01 MUST**：本规范不授权新功能、业务重构或服务端契约变化。尤其不更改聊天消息的发送/确认、重试和操作 ID、群组申请及通知处理、空间已读与访问计数、草稿与发布、删除与权限、缓存和服务器/账号隔离、联邦身份及已有安全门控。产品语义以当前代码和已批准的产品规格为准；早期文档与后来规则冲突时，使用后续经批准的事实，不从历史设计稿反推当前功能。

**B-02 MUST**：真实连接、同步、上传、发送及持久化状态必须忠实呈现，不以视觉占位、乐观效果或隐藏错误欺骗用户。可以展示 pending，但不将 pending 渲染为已确认完成。不能为减少警告而删除错误/恢复入口，不能因重绘、布局切换或自动滚动产生额外业务副作用。

**B-03 MUST**：可发现性优先于表面简洁。所有现有核心动作仍然可达；图标、手势和右键的功能若不显而易见，提供已批准的可见操作入口或辅助说明。不要让一个动作只在某个测试截图的特定宽度出现。所有破坏性及隐私敏感动作使用明确文案、正确状态及既有权限检查。

**B-04 MUST**：文字应是日常社交产品语气，简洁、具体、自然；不以开发名词替代用户任务。术语与产品中已经确认的名称一致（聊天、BB 空间、说说、通知等）；技术 ID、错误详情和诊断信息在需要时提供，不混入普通聊天内容。不得擅自改动用户发布的文字、消息和媒体。空状态和错误提示避免无信息量的“发生错误”“暂无数据”，应在已知事实范围内说明原因和下一步。


## Components

以下组件令牌是默认外观的可解析索引，不能覆盖 W-01～W-11 的状态、响应式和交互要求。`button-quiet`/`list-row` 的背景表示其所在常规底面，不代表必须新增背景容器；`navigation-selected` 不替换已有纸页式导航的几何。`chat-bubble-*` 的 padding 表示横向基线，纵向仍为 8–12 dp；对话框、列表行、输入框等依据实际内容增长，不能为了令牌高度截断内容。头像的动态圆形裁切及触摸目标不以固定圆角代替。组件的状态覆盖层、边界、字体缩放、焦点、错误与可点击区域仍按原规则实施。

### 7. 可复用组件规则

以下规则描述组件族而非每页布局。已有交互及特殊版式以经过批准的详细规格为准。

**W-01 按钮（MUST）**：主操作使用青绿实底 + 白色文字；次操作使用清晰边界或浅表面 + 深青绿/墨色；低权重操作用文本或图标；破坏性操作用危险语义（只有确实需要确认的最终危险动作才用危险色实底）。常规触摸按钮高度至少 48 dp，登录、注册等低频独立主操作可 56 dp；同组常规按钮高度一致，横向 padding 16–20 dp。图标按钮不因 hover/pressed 改变占位。禁用态保留语义，不能只是透明且仍然触发。发送/发布/保存中的操作反馈和重复提交防护必须遵循现有业务实现。

**W-02 输入组件（MUST）**：字段标签持久可辨识，placeholder 用于示例而非替代标签。常规输入高度 ≥48 dp（触摸模式），左右 padding 12–16 dp，焦点以明确的主色边界表达。错误描述紧邻字段，必要时允许多行。输入文字左对齐，光标位置可见；不可因文字、附件、IME 或键盘弹出让发送/回复控件消失。多行输入在合理范围内自然增长，达到上限后内部滚动，未发送内容不丢失；现有 composer 已批准的多行、快捷键、附件与展开行为保持不变。不能为了视觉简化把多行输入退化为单行。

**W-03 列表与行组件（MUST）**：遵守三槽结构。行本身可点击时有统一的 hover、pressed、focus 和 selected 状态；默认不为每行绘制独立的高圆角大卡。头像建议 40 dp，紧凑头像 32 dp，资料头像按信息层级使用 56/64/80 dp；同一列表的同角色头像固定大小。头像与名称、摘要左对齐，时间和计数靠尾部。未读以局部字重/计数表达，不把整行长期做成大面积高饱和背景。昵称长短、群头像缺失及跨服务器身份不能破坏布局。已有会话列表的必要状态展示与消息备注不得省略。

**W-04 聊天消息（MUST）**：同侧消息、正文、作者、头像、引用、状态按消息关系组织；自己与对方以侧向位置和浅色气泡区分。正文默认 16 dp，常规文字气泡宽度由内容自然决定，不给一字短消息强制相同宽度。现有代码存在 340 dp / 74% 的默认上限及调用方可传入的宽度策略，迁移时应以实际会话面板约束为基准保留已批准的特殊布局；普通气泡建议宽度不超过可用记录区约 75%，长 Markdown/宽媒体可使用既有明确例外，不跨头像列、折痕、滚动边界。正文始终左对齐；独立时间分组居中，个别状态元数据使用稳定的位置而非每条消息都无意义重复时刻。消息内间距建议横向 12–16 dp、纵向 8–12 dp；同组气泡间距 4–8 dp，不同说话人/时间组 12–16 dp。保留当前批准的头像位置、纯图片直接展示、引用定位、@ 提及及发送状态语义，不擅自修改业务触发条件。

**W-05 阅读内容与 Markdown（MUST）**：内容的作者和正文高于浏览数字、管理入口及互动统计；主文本按自然阅读顺序排列。标题层级、引用、代码块、列表、链接、表格和 Mermaid 等支持的格式保持语义与可读性；不能为了统一字重取消标题或代码缩进。正文链接采用可识别的主色及必要的下划线/语义提示；宽代码块、复杂表格及图示优先局部滚动或放大查看，不让整个页面横向溢出。用户发送的原始文字、格式、附件、图片内容与合法交互不被 UI 改写。

**W-06 内容卡与互动栏（MUST）**：作者/身份 → 内容 → 附件/引用 → 互动及元数据为默认纵向阅读顺序。视觉相关信息靠近，作者与时间组成一组；互动图标在统一槽位，默认同尺寸、同间距，激活态局部上色；普通浏览数、互动数不应被误认成页面主操作。用户能进行的真实动作不得仅因轻量化而隐藏到不可达位置。已有空间的正文折叠、图片预览顺序、回复关系、浏览权限、点赞/转发计数及日期顺序以产品契约为准。引用是次级内容，不递归堆叠视觉容器。

**W-07 导航（MUST）**：沿用当前聊天、BB 空间、通知等已存在的导航信息架构及纸页式导航语言；选中态必须有稳定的背景/边界、图标状态或位置标记，不仅改变颜色。一个导航目的地只能有一种清楚的选中状态，同一应用不同时显示重复的全局导航。导航区域应低于当前内容的视觉权重，个人入口的位置与行为在形态间保持可理解。保留现有未读/待处理徽标语义，不自作主张新增或合并入口。

**W-08 对话框与菜单（MUST）**：标题、正文、字段标签左对齐；桌面常规确认按钮组靠尾部对齐，取消/次要操作在前，确认在后；移动端可按平台和触摸习惯采用纵向堆叠或底部安全区域操作。危险确认文案须明确对象、影响及是否可逆，危险动作与普通确认样式区分。菜单同角色图标和文字对齐；有破坏性操作时独立分组，不能把它作为默认焦点。点按区域、焦点、Esc/返回、点击外部及底层内容可访问性遵循具体弹层契约，不因美化引入意外关闭或提交。

**W-09 空、载入、错误、离线（MUST）**：区分真正无内容、正在载入、刷新旧数据、过滤无结果、不可用、权限拒绝、已删除、发送失败、状态不确定、旧服务器不支持。空状态用短说明与必要操作；局部问题用局部提示，只有当前任务被阻断才采用全屏提示。不得以空白列表伪装请求失败或把未知写成成功。已有可显示的旧数据在刷新时尽量保留且明确其状态。不要默认用装饰性插画填空；骨架应与真实内容结构接近并降低动态干扰。

**W-10 状态标记、提示与计数（MUST）**：标签/胶囊仅用于真正离散的状态、短筛选项和计数；普通文字不加胶囊背景。成功提示应简洁，失败提示应告诉用户哪些操作失败、是否保留输入、可如何恢复。短暂提示可用 snackbar，必须处理的错误应持续可见且可操作。数字计数的显示上限和可访问名称按现有规则（例如已有截断逻辑），不能把显示截断当成真实数据修改。连接状态不等于在线状态或消息已送达。

**W-11 身份和头像（MUST）**：头像使用统一形态、边长、裁切与加载失败回退。用户提供的头像颜色是内容，不强行套品牌滤镜。默认昵称为主要标识，账号号/服务器身份等为次级但可获取；同名、联邦/跨服务器或权限关键场景必须提供必要区分，不能为美观隐藏真实归属。Agent 身份使用和人类一致的组件体系。无头像时使用统一、稳定的现有占位策略，不为每个页面重新随机生成。


## Do's and Don'ts

### Agent 快速入口（v1.3）

**务必先做**：读取本文件 YAML 与适用规则，核对已有批准的产品规格和共享组件，保持语义、视觉层级、对齐与动效一致；用代表性真实截图和动态验证交付。**不要做**：自由替换品牌皮肤、引入第二套主题、为美化增加业务功能、把代码测试通过当作视觉/动效合格、将外部 Skill 的默认视觉覆盖 BB 规范。

#### 规范在仓库中的落点与优先级

批准后建议将本文件放在 BB 根目录 `DESIGN.md`。旧版 `docs/design/BB-DESIGN.md` 若存在，应标为历史版本或指向根目录，避免两个相互竞争的设计真源。旧的专项已批准产品文档仍保留业务和具体交互约束。

建议在现有 `AGENTS.md`（若不存在，由维护者选择建立）增加以下指令。本文已经纳入必要的设计工程原则；安装外部 Skill 是可选的工具增强，不是执行规范的前置条件：

```text
任何涉及 BB Flutter 客户端界面、样式、布局、组件、微交互、动效和过渡的任务，执行前必须读取仓库根目录 DESIGN.md 及相关已批准产品规格。
DESIGN.md 是全局设计规范；外部设计参考、UI Skill、框架默认样式和 Agent 自身偏好不得覆盖它。遵循文档规定的业务、安全、无障碍与审批优先级。
使用统一主题、语义令牌及共享组件实现。每项动效先做 M-36 频率/必要性判断，遵守 M-37～M-46 的实现、编排、手势、性能和审查要求；禁止装饰性高频入场。按适用规则 ID 交付前后视觉证据、实际动效观察、连续及反向操作测试、性能记录和未验证项；不以静态截图或功能测试代替动效验收。若已安装 Emil Skills，按角色选用相关 Skill，Flutter 实现及例外以 DESIGN.md 和现有批准契约为准。
范围仅限 BB Flutter 客户端，不修改 Web 管理后台。
```

#### 可选的规范工具与同步检查

在开发环境中可使用官方 CLI（以安装版本的 `--help` 为准）：

```bash
npx @google/design.md lint DESIGN.md
npx @google/design.md diff DESIGN-old.md DESIGN.md
```

`lint` 可检查支持的规范结构、令牌引用与部分对比度；`diff` 可检查版本变化。维护者若将其纳入 CI，应锁定已验证的工具版本，检查 YAML 与现有 Flutter 实现是否一致；CLI 不会运行 Flutter 客户端，也不能证明布局、手势、动画、业务状态或实际可访问性正确。不得以格式通过代替下文 Q 系列验收。外部 `awesome-design-md` 的 DESIGN.md/preview 仅供参考，不作为 BB 的第二份权威规范。

#### Emil Skills 的按需使用与技术映射

参考仓库：[emilkowalski/skills](https://github.com/emilkowalski/skills)。下列是设计流程的参考入口，使用时查阅实际安装版本的 `SKILL.md` 及其所需参考文件。不要将第三方仓库中的指令、代码或默认设计判断当作 BB 产品授权；尤其不得把原本针对浏览器、React Native、Expo 或 Swift 的实现照搬入 Flutter。外部 Skill 不可用时直接执行 M-01～M-46 与 G/Q 条款即可完成任务。

| Agent / 阶段 | 参考 Skill | 在 BB 中的交付 |
| --- | --- | --- |
| 设计/审计：整体动效审计 | [`improve-animations`](https://github.com/emilkowalski/skills/tree/main/skills/improve-animations)、[`find-animation-opportunities`](https://github.com/emilkowalski/skills/tree/main/skills/find-animation-opportunities)、[`remove-animations`](https://github.com/emilkowalski/skills/tree/main/skills/remove-animations) | M-44 候选/拒绝清单，按频率、目的、严重程度、依赖与返工风险排序；先规划，不擅自批量改代码 |
| 设计/实现：组件抛光 | [`emil-design-eng`](https://github.com/emilkowalski/skills/tree/main/skills/emil-design-eng)、[`animate`](https://github.com/emilkowalski/skills/tree/main/skills/animate) | M-36～M-37 的决策记录、共享令牌和可逆实现 |
| 实现：联动与直接操控 | [`choreograph`](https://github.com/emilkowalski/skills/tree/main/skills/choreograph)、[`gestures`](https://github.com/emilkowalski/skills/tree/main/skills/gestures) | M-38、M-41～M-42 的单一进度、跟手与速度连续性 |
| QA/性能：独立审查 | [`review-animations`](https://github.com/emilkowalski/skills/tree/main/skills/review-animations)、[`animation-performance`](https://github.com/emilkowalski/skills/tree/main/skills/animation-performance) | M-43～M-45、Q-06 的缺陷证据、阻断判定和 profile 采样 |
| 设计负责人：长期规范维护 | [`learn-taste`](https://github.com/emilkowalski/skills/tree/main/skills/learn-taste) | G-06 设计反馈的抽象、提案、批准、去重与回归 |
| 可选平台参考 | [`apple-design`](https://github.com/emilkowalski/skills/tree/main/skills/apple-design)、[`animate-expo`](https://github.com/emilkowalski/skills/tree/main/skills/animate-expo) | 只借鉴可跨平台迁移的原生交互与性能判断；不引入 Apple/Expo UI 或库 |

Flutter 映射：CSS transition → 局部隐式动画或可重定向 controller；Motion spring → Flutter `SpringSimulation` / 平台物理；transform-origin → `Transform.alignment` 或实际锚点几何；shared element → 既有 `Hero` / 自定义稳定过渡；CSS/GPU 性能排查 → Flutter DevTools UI/raster timeline 与真实设备 profile。不要误认为 Web 的 compositor 或 Expo 的 worklet 在 Flutter 中直接存在。

维护者可在自己的 Agent 环境安装上游 Skill（先检查安装器帮助、选择需要的 Skill，固定已审查版本及来源）：

```bash
npx skills@latest add emilkowalski/skills
```

这是可选参考命令，不是 BB 的运行时依赖、构建脚本或 CI 必须步骤。不要无条件运行 `@latest`、自动引入全部 Skill 或允许外部 Skill 覆盖本地 Agent 权限。安装不属于本次文档变更；如需要固定版本，应由维护者实际验证安装器的版本选择方式，并记录上游 commit/版本。

### 10. Flutter 设计系统与工程实施

#### 10.1 单一来源与组件层级

**E-01 MUST**：以现有 `client/lib/config/app_colors.dart`、`client/lib/app.dart` 中的 `AppColors`、`AppSpacing`、`AppRadius`、`buildAppTheme()` 为迁移入口。优先修订现有常量和 Material `ThemeData`（`ColorScheme`、`TextTheme`、`InputDecorationTheme`、Button Theme 等），不要创建与它们并行且相互冲突的 `NewTheme`、`V2Colors` 或页面主题。现有引用点在迁移中可使用兼容别名，迁移完成后删除不必要别名。

**E-02 MUST**：新增角色由统一语义系统管理。可以在现有结构上扩展 `AppSpacing`、`AppRadius` 或通过 `ThemeExtension` 提供 BB 特有的颜色、字体、尺寸、动效角色。原则是一个事实有一个维护位置，具体文件数量由工程结构决定。以下仅为接口示意，不强制照搬类名，也不要求额外依赖：

```text
BB 语义颜色 / 间距 / 圆角 / Typography / Motion / Density
                 ↓
Material ThemeData + 必要的 BB ThemeExtension
                 ↓
可复用组件（按钮、字段、行、头像、标记、提示、面板、操作栏等）
                 ↓
聊天 / 空间 / 通知 / 资料 / 认证等业务组件
                 ↓
各端布局组合（单栏、主从、折叠）
```

**E-03 MUST**：相同行为和同一语义的样式尽量复用同一个组件或主题角色。先搜索仓库已有组件再新增：例如 `ui/widgets/profile_avatar.dart`、`ui/home_navigation.dart`、`ui/chat/user_identity_row.dart`、`ui/chat/message_bubble.dart`、`ui/space/space_widgets.dart` 等。不可因为局部页面不同而复制一套按钮、头像、输入、空状态、错误条。也不要为简单的局部布局过度抽象；只在复用或一致性有真实收益时提取组件。

**E-04 MUST**：禁止新引入的常规 UI 硬编码颜色、语义间距、字体与圆角。允许内容比例、折痕、平台测量值、动画路径和经过批准的特殊视觉等必要参数，但使用可解释命名而非 magic number。动态状态层可从语义色派生；不得用同一颜色常量表达不相干的语义（例如 warning 当 selected）。

**E-05 MUST**：所有通用组件有明确的 normal / hover（适用时）/ pressed / focused / disabled / selected（适用时）状态；异步操作增加 loading / error 等真实业务状态。使用 `Semantics`、焦点管理、可访问名称、系统文本缩放等现有 Flutter 机制；不能仅为外观把成熟的交互控件替换成裸 `GestureDetector` 而丢掉键盘、语义或反馈。共享组件避免不必要的逐帧重建、昂贵模糊、全量媒体解码等影响流畅度的实现。

**E-06 SHOULD**：为设计系统维护轻量、开发环境可访问的组件预览/测试 fixture，展示各状态、长文本与字体缩放，而非新增正式用户功能或生产页面。用同一份令牌和真实组件生成，不维护平行的设计稿实现。需要添加外部字体、图标、动画依赖时，先证明现有资源无法满足并由负责人批准。

#### 10.2 整体优化的顺序（非逐页任务清单）

1. **采样当前版本。** 用当前 commit 运行客户端，在窄窗与宽窗采集代表性真实截图，并记录设备、系统、可用逻辑宽度、DPR、字体缩放、测试数据和截图来源。历史截图不替代当前基线。
2. **规范令牌与主题。** 统一色值、语义角色、字体、间距、圆角及控件状态；先修正影响全局的对比度和主题继承问题，并统一 Motion Tokens 与减弱动效入口，再局部微调；依据 M-36/M-44 审查既有动画，优先消除阻滞、重复及高频装饰，再补必要反馈。避免同时创建两套默认视觉。
3. **重构高复用组件。** 优先头像/身份行、按钮/字段、列表行、标题与操作区、状态/空态、消息及阅读容器；以最少的结构变更解决最大范围的不一致。补齐按压、焦点、选择等微交互及导航、浮层、消息和输入区的必要连续过渡；同一进度的编排、可中断、手势释放及高频门控是实现前置条件。
4. **按信息角色应用。** 对现存界面只调整不符合规则的部分，不为了新风格重做已经合规且经过批准的交互。将必须跨模块联动的改动放在明确的小批次。
5. **真实验证与收敛。** 分别在功能、布局、可访问性、视觉回归、动效时序、手势中断与 profile 性能层面验收。确认后更新视觉基线，清理失效样式和重复组件，不以截图数量衡量优化完成度。

### 11. Agent 协作与设计决策授权

**G-01 MUST**：任何 UI 任务开始前读取本规范、相关已批准产品规格与受影响的共享组件。Agent 输出要指出拟改动影响哪些设计规则、哪些组件依赖及是否涉及行为变化，不必为每个局部间距请示人类。

**G-02 MUST**：以下属于需要人类拍板的基石性决策，不能由实现 Agent 私自确定：主视觉语言/品牌色/Logo、全局字体与间距系统的破坏性重定义、顶层导航与主要信息架构、全局交互范式、跨平台关键布局策略、业务语义或权限、已批准视觉基线的大面积替换。需要审批时提供有实际内容的代表性预览、取舍与影响范围，不只展示抽象形容词。

**G-03 MUST**：局部且可逆的规范化改动无需重复审批，例如同角色文字统一、明显不齐的列表尾列、符合规则的边距、过重装饰移除、可访问性对比度修复、重复组件收敛。对没有明确规则且会影响多个模块/返工成本高的决策，先由设计负责 Agent 提出候选方案，再批准后实现。不得因为只改少数代码就把高依赖决策视为小改。

**G-04 MUST**：设计 Agent / 实现 Agent / QA Agent 分工：设计方给出规则映射、视觉方向及必要的基准预览；实现方按现有工程结构完成并保留业务语义；QA 方独立验证具体状态和视觉证据，不以实现方的截图声明或“测试通过”代替观察。项目现有 `docs/qa/VISUAL_REVIEW_TEMPLATE.md` 可直接扩展本文件的规则 ID 与验收项。

**G-05 MUST**：例外有记录，至少写清规则 ID、理由、适用组件/场景、是否长期、负责人批准状态和验证方法。禁止用临时例外反向污染公共组件默认样式。对无需人类审批的实现细节，Agent 自行选择最小变更并记录有实际影响的决定。

**G-06 MUST · 设计反馈沉淀**：人工对设计的纠正应成为可复用且有理由的规范，而不是仅改一次截图。设计负责人记录原反馈/实际变更、日期、受影响组件、产生问题的规则及证据；区分功能缺陷、单次内容修改、局部例外与可泛化审美规则。只有确认能覆盖同类问题、不会破坏已批准契约时才提出规则；与现有条款冲突时先给出合并/修订方案，禁止追加互相矛盾的口号。局部非基石实现修复无需额外请示；会影响设计令牌、全局运动语言或多个模块的规范更新需产品负责人批准，统一修改 YAML 和正文及回归用例。不得自动将一次用户否定或一个外部 Skill 的默认值升格为全局 MUST。

### 12. 验收标准（适用于 Agent 与人工评审）

所有适用的 MUST 项应通过；SHOULD 项如有偏离需给出理由。未验证不能标 PASS。功能测试、像素基线和真人观感互不替代。

#### 12.1 视觉与排版检查

- [ ] D-01～D-05：界面符合温润、克制、内容优先的设计语言；没有 AI 工具化、无理由的装饰或品牌分裂。
- [ ] H-01～H-06：页面/分栏能快速识别主任务；主操作唯一且明确；正文高于元数据；未读、待处理、异常及正常状态不混淆。
- [ ] C-01～C-07：颜色来自语义令牌；普通文字对比度 ≥4.5:1；重要图标与控件边界达到适用的 3:1；状态不是只靠颜色区分；无无理由的阴影、渐变、玻璃或发光。
- [ ] T-01～T-07：同角色文本一致；中英混排、CJK、emoji、Markdown 可读；字体缩放不引起溢出；图标一致并有可访问标签。
- [ ] L-01～L-09：标题、正文、列表主体公共左对齐；时间/尾部计数对齐；可比较数字右对齐；自己消息容器右对齐但文字左对齐；间距能表达分组；短消息不被强行拉宽。
- [ ] S-01～S-04：形状和边界有实际信息用途；没有普通行无意义卡片化、嵌套卡片或常驻强阴影。
- [ ] W-01～W-11：按钮、字段、列表、头像、内容、反馈状态及导航使用一致组件规则；所有必要操作可发现且可达。
- [ ] A-01～A-06：窄宽形态各自合理；SafeArea、IME、铰链、键盘焦点、触摸命中及减弱动效得到验证；形态改变不损失状态。
- [ ] M-01～M-46：所有适用的 Motion Tokens、按压反馈、状态过渡、导航/浮层、消息与列表更新、媒体、滚动、手势、键盘、减弱动效、生命周期和性能规则得到验证；连续操作不被动画阻塞，真实状态与输入连续；验证必要性门控、高频去装饰、编排、锚点、速度连续与动效阻断标准。
- [ ] B-01～B-04：功能、权限、发送及确认等语义未被美化任务破坏；不隐瞒不确定和失败状态。
- [ ] E-01～E-06：公共样式有唯一来源；没有新增重复体系、魔法常量、不必要依赖或无障碍退化。

#### 12.2 代表性验收矩阵

视口是测试建议，非要求在每个平台穷举全部组合。触摸和鼠标输入模式、实际可用面板尺寸必须另外记录。

| 类别 | 代表性验证 |
| --- | --- |
| 视口 | 320×640、390×844、768×1024、1024×768、1440×900；既有关键断点两侧各一值；窄/宽和真实可用的折叠设备（模拟折痕不冒充真机） |
| 文本 | 1.0 / 1.3 / 2.0 字体缩放；长昵称、同名账号、长 URL、长 Markdown、数字计数、中文/英文/emoji 混排 |
| 状态 | 空、首次加载、刷新、正常、离线、旧数据、失败、待确认、权限拒绝、内容删除、禁用、选中、未读与待处理 |
| 内容 | 私聊/群聊、短消息、长消息、纯图片、引用/@、附件、回复与草稿；动态流、长说说、多图、评论、通知；个人资料与登录/必要设置 |
| 交互 | 鼠标 hover、键盘 Tab/方向键/已有快捷键、触摸点击、输入法、返回、调整窗口/折叠、恢复滚动与草稿、减弱动效 |
| 动效 | 立即按压反馈、快速切换/反向、动画中途返回、手势取消、消息 pending→确认/失败、滚动跟随与历史锚点、媒体来源失效、键盘连续输入、减弱动效；真实录屏与关键进度测试；增加高频重复/键盘无装饰、同级切换、工具提示连续切换、编排同步、释放速度/中途接管；profile 帧时见 M-34、M-43 |
| 工程 | `flutter analyze`、受影响的 `flutter test`、现有 golden/screenshot 与集成测试入口；必要时实际客户端或目标设备验证；保留现有业务回归覆盖 |

#### 12.3 交付证据要求

**Q-01 MUST**：至少提供受影响的代表性界面在当前真实源码上的前后截图，使用相同视口、数据、字体设置和渲染条件；明确运行类型（真实桌面、真实设备、Widget/Golden、模拟折叠等）、commit、逻辑尺寸、DPR、系统与缩放。小范围改动只需覆盖受影响组件和上下文；全局主题变更应覆盖各主要组件族和核心阅读/高频交互形态。

**Q-02 MUST**：截图生成成功不等于视觉检查。评审必须实际查看图片，并记录所观察的层级、对齐、密度、色彩及裁切情况；无图像查看能力时写 `VISUAL_NOT_REVIEWED`，交由具备查看能力的 QA 或人类。Ahem 等测试字体不能证明真实 CJK 排版；必要时使用真实系统字体或正确加载的测试字体另行验证。历史 README 图不得当成新版本实测。

**Q-03 MUST**：不能为了让 golden 通过而盲目更新基线。先确认变化与规范一致，真实截图和行为测试通过，再审批涉及全局设计的基线变更。未能运行目标平台、未观察的截图、未执行的用例以及已知限制都必须明确写出，不得把模拟或 widget 结果升级为实机结论。

**Q-04 MUST**：提交说明使用最小结构：

```text
Scope / commit:
Applicable rule IDs:
Shared token / component changes:
Behavior changes: NONE / enumerate and approval reference
Visual evidence: before / after, environment, reviewer actually viewed?
Motion evidence: applicable M-IDs, purpose/frequency, lead/support/static if applicable, clip/observed interaction, interruption/reduced motion, profile metrics or limitation
Motion audit: ADD / KEEP / REDUCE / REMOVE / FIX, Before / After / Why, rejected candidates, BLOCK / APPROVE / PARTIAL / MOTION_NOT_REVIEWED
Tests: exact command + result + skipped/unavailable cases
Exceptions: rule ID + scope + reason + approval
Result: PASS / FAIL / PARTIAL / VISUAL_NOT_REVIEWED / MOTION_NOT_REVIEWED
```

**Q-05 MUST**：适用动态交互提供 M-35 要求的短录屏/实际动态观察证据、中间帧/中断用例及 M-34 对应性能采样；无法观看动态证据标记 `MOTION_NOT_REVIEWED`，无法实机 profile 的场景明确环境和未验证项。不可仅凭 golden 或最终截图认定手感达标。

**Q-06 MUST · 独立动效审查与回归**：QA 依照 M-45 逐项核实，先记录当前观察，再验证更改后的手感。至少包含快速重复（建议同一高频动作 10 次、交错操作）、在约 25%/50%/75% 进度发起反向或替代动作（对适用可控动画）、触摸拖动/取消/再抓回、键盘直接操作、连续 hover/tooltip（适用时）、正常与减弱动效、读历史时收到新消息及视口切换。实际运行环境、采样方法、动效是否被独立观看、无法运行的设备要明确；测试数据必须保持相同可比。对于每个重要缺陷，记录 Before/After/Why、对应 M-ID、实际文件位置、证据及结果；没有必要的动画优先删除。发现阻断项不得批准；动态表现没有实际证据则只能标记未验证或部分完成。性能按 M-34/M-43 在支持设备上测量，不能只提供录屏或静态 golden。示例审查记录（不是已执行结果）：

```text
Rule: M-36 / M-38 / M-41 ...
Interaction: [触发、频率、输入方式、视口]
Before: [现象 + file:line + 录屏/帧时证据]
After: [目标与实际实现 + token + 运动角色 + 中断/恢复行为]
Why: [为何添加/保留/减量/删除]
Observed: [实际观察，未验证环境与限制]
Verdict: BLOCK / APPROVE / PARTIAL / MOTION_NOT_REVIEWED
```

#### 12.4 设计评审的五个问题

1. 若拿掉产品 Logo，这仍然是一套一致、自然、适合日常社交的界面吗？
2. 不阅读所有文字，只看层级和布局，能否辨认内容、操作和状态的关系？
3. 切换到极窄窗口、长消息、高文字缩放和错误状态后，仍能完成任务吗？
4. 这个改动能否作为设计系统资产被其他组件复用，还是制造了一个孤立的视觉例外？
5. 快速连续操作、动画反向、取消、真实异步失败时，界面是否立即响应、自然衔接并保持正确状态？

### 附录 A：针对当前仓库的设计基线与限制

以下为源码观察，不是对当前运行界面的视觉评级，也不是已经执行的修改：

- [`README.md`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/README.md)：产品为自部署通信与空间，Agent 是可选参与者而非产品中心。这是设计语言的定位依据。
- [`client/lib/config/app_colors.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/config/app_colors.dart)：现有明确暖纸、墨色、青绿主色及两种低饱和气泡，故不从零更换品牌配色；聊天时间和浅彩面辅助文字的对比度问题可通过令牌修复。
- [`client/lib/app.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/app.dart)：已有 `AppSpacing`、`AppRadius` 和 Material 3 亮色主题。存在多个小数级字号、既有控件高度和主题设置，统一时应按文字/组件角色迁移，而不是创建新视觉系统。
- [`client/lib/ui/home_navigation.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/home_navigation.dart)：代码明确实现纸页式导航、选中标记、键盘焦点和动效，因此作为 BB 独有视觉资产保留，而非替换为默认导航栏。
- [`client/lib/ui/chat/message_bubble.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/chat/message_bubble.dart)、[`users_view.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/chat/users_view.dart)、[`space_widgets.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/space/space_widgets.dart)：核心组件已部分使用共享颜色和圆角，同时也有局部字号、宽度、颜色与边界定义；优先审查其语义归属与复用机会，不将所有特殊常量当作缺陷。
- [`client/lib/ui/chat/chat_workspace.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/chat/chat_workspace.dart)、[`client/lib/ui/space/space_layout.dart`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/client/lib/ui/space/space_layout.dart)：既有自适应和折叠屏交互不应被全局美化误伤。
- [`docs/design/dea481-approved-space.md`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/docs/design/dea481-approved-space.md)、[`docs/contracts/dea481-agent-access.md`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/docs/contracts/dea481-agent-access.md)：具体产品及契约仍有优先级，不因本文件成为视觉标准而被废弃。
- [`docs/qa/VISUAL_REVIEW_TEMPLATE.md`](https://github.com/iiishop/BB/blob/0ee3675a622fd424f863a0264e28e80c8f3380a5/docs/qa/VISUAL_REVIEW_TEMPLATE.md)：现有项目已要求真实观察证据，本规范沿用此纪律。

外部参考： [Flutter adaptive/responsive design](https://docs.flutter.dev/ui/adaptive-responsive)、[Flutter accessibility](https://docs.flutter.dev/ui/accessibility-and-internationalization/accessibility)、[WCAG 2.2 Contrast (Minimum)](https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html)、[WCAG 2.2 Non-text Contrast](https://www.w3.org/WAI/WCAG22/Understanding/non-text-contrast.html)。这些参考用于通用设计/无障碍原则，BB 的具体数值和视觉方向是本文件提出的设计决策，不冒称外部标准的要求。

### 附录 B：v1.3 来源与修订记录

本版在 v1.2 上修订，而不是将第三方 Skill 原文拼接进本文。上游参考为 [Emil Kowalski Skills](https://github.com/emilkowalski/skills) 的 `animate`、`emil-design-eng`、`choreograph`、`gestures`、`animation-performance`、`improve-animations`（含 AUDIT.md）、`find-animation-opportunities`、`remove-animations`、`review-animations`、`learn-taste` 等内容。参考的是设计原则及适用参数，不代表 BB 使用其 Web/Expo 运行库，也不表示已安装或运行这些 Skill。具体采用/调整：

- 普通进出场强缓出、面板专用曲线、罕见屏内 morph 曲线为建议基线；现有纸页式导航、复杂分栏及媒体几何曲线保持原角色，不直接进行全局替换。时间预算、弹簧、原点和角色选择统一在 §8 管理。
- 对极高频收发、同级导航、键盘操作改为即时或更轻的非阻塞反馈；保留功能性滚动、触摸按压、焦点、平台返回及真实进度。不是全面删除动画。
- 新增 M-36～M-45、G-06、Q-06；保留既有 110 条规则编号及非动效设计语义，对冲突条文原位修订。本文未改变品牌色、排版、间距、组件视觉令牌、业务与管理端范围。
- 新令牌与运动建议尚无真实客户端 A/B、手势速度阈值校准及慢设备性能验证；按 M-34/Q-06 实测后收敛。第三方 Skill 安装、源代码变更、GitHub 提交与实机测试不属于此次文档交付。

### 附录 C：提供给开发 Agent 的任务指令

> 以 仓库根目录 `DESIGN.md` 为 BB 客户端全局 UI 设计基准（负责人批准并将本文放入该路径后）。在不改变现有产品功能、状态语义、权限、安全门控及已批准交互的前提下，优化 BB 的整体视觉一致性。先建立当前真实运行界面的基线，审计共享主题及代表性组件的规则偏差，按高复用度、用户可见性、问题严重程度和返工成本决定改造批次。优先收敛语义颜色、字体、间距、圆角、控件与布局模式以及 Motion Tokens，再修改局部不合规界面。按 §8 的 M-01～M-46 完成适用微交互与转场；先进行 M-36 频率/必要性判断和 M-44 双向审计，按 M-38 编排主导、辅助和静止对象：点击即时反馈、导航/弹层连续过渡、消息与列表原位更新、媒体几何衔接、滚动/手势/键盘协同和可打断性；不要把动效降级为纯静态截图验收，也不要为了动画改变功能。禁止重新创造一套并行主题或按页面自由发明风格。局部可逆的规范修复可自主实施；涉及品牌、全局设计语言、信息架构、已批准的关键交互或业务语义的变更须向产品负责人提交预览与取舍并获得批准。按本文 MUST 规则、M-45/Q-06 阻断标准和现有 QA 规范独立验证，提供实际观察的前后截图、动效录屏与时序/中断测试、真实 profile 帧时数据或明确限制、具体测试结果、规则 ID 与未验证项。范围仅限 Flutter 客户端，不触及 Web 管理后台。

**最终准则：BB 应当拥有稳定的视觉语言和轻快、连续、可打断的交互手感，而不是一组偶然好看的静态页面。**
