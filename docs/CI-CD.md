# CI/CD

PR 和 main 由 `ci.yml` 检查。全平台打包由 `release.yml` 负责，另有独立的 Windows 和 macOS PR 测试包。各工作流使用 GitHub 官方 runner。

## 触发条件

| 事件 | CI | 平台打包与发布 |
| --- | --- | --- |
| 普通分支 push | 无独立运行 | 无 |
| 普通 PR（opened / synchronize / reopened / ready_for_review） | 范围与版本检查，以及改动涉及的子系统 | Windows、macOS 沿用各自的 PR 路径过滤 |
| 纯版本 PR，可伴随发行说明 | 范围与版本、发布策略的标准库回归 | 命中路径的 Windows、macOS 工作流只运行 Linux 范围判断，平台作业跳过 |
| 版本和代码、依赖等混改 PR | 按普通 PR 计算范围 | 按普通 PR 计算范围 |
| push 到 main | 全量，包括单架构 Android 构建 | 无 |
| 手动运行 CI | 全量，包括单架构 Android 构建 | 无 |
| 手动运行 Release，包括选中 tag | 版本与发布判定，打包内含平台检查 | 全平台测试包留在本次运行的 artifact，版本带 `.test.<12位SHA>` |
| push 正式 `v*` tag | 同一提交的可复用 CI，Android 检查由打包作业负责 | 全平台安装包，全部作业成功后发布 `SHA256SUMS` 并回下载校验 |

版本与构建号来自 `client/pubspec.yaml` 的 `version`。正式 tag 必须与其中的发布版本匹配。打包作业使用 `meta` 核实的完整提交 SHA 签出源码。上传前和回下载后都会核实远端 tag 指向该提交，并校验固定的十个资产。回下载还校验每个资产的哈希。

## PR 门禁做什么

`plan` 使用 PR 事件提供的完整 base/head SHA，检查 PR 的净 diff 与 GitHub 合并提交。两个 diff 都须证明 `client/pubspec.yaml` 的同一个 `version` 值是唯一修改，允许同时修改 `docs/RELEASE-NOTES.md` 或 `client/CHANGELOG.md`。预发行标识的每个点分段都须非空，版本的三个数字须适合 Dart 整数。构建号须为正整数，并为 Flutter 的 x86_64 APK 分包预留 4,000 的偏移，因此上限为 2,147,479,647。依赖、锁文件、assets、共享契约及 CI 脚本等改动按普通 PR 判断。版本快路径无法确认时走常规范围，合并范围也无法确认时运行全量 CI。

Windows 和 macOS 各自的范围作业只在命中原生 PR 工作流过滤时运行。它们复用同一个标准库脚本，使用 Linux runner，且无需安装 Flutter 或平台依赖。原检查名称保留。截至本次审计，GitHub 的 `main` 没有 required status checks。命中工作流但条件跳过的作业报告 skipped，工作流被路径过滤时不会产生该作业的检查记录。[GitHub required checks 说明](https://docs.github.com/en/enterprise-cloud@latest/pull-requests/how-tos/merge-and-close-pull-requests/troubleshooting-required-status-checks)

正式 Release 依赖同次运行的可复用 CI 和所有打包作业。Android 在正式打包中生成三个 ABI APK 及 AAB，运行 `:app:testUpdateInstaller`，再检查拆分的 arm64 APK 签名及两项 arm64 原生库。构建或校验失败会阻断发布。普通 PR 和 main 继续使用现有单架构检查及验收包。

- **Flutter**（`client/` 存在且改动涉及）：`scripts/run_flutter_tests.sh client`，`QA_REQUIRE_INTEGRATION=1`、`QA_REQUIRE_WIDGET_TESTS=1`，套在 `xvfb-run` 里跑 Linux integration。QA 日志和 `results.tsv` 作为 artifact 上传。
- **服务端**（`server/`）：`uv sync --frozen` → `uv run pytest -q` → `uv run ruff check .`
- **DSH 插件**（`dsh-plugin/`）：同上。插件的 `bb-auth-contract` 是 `../server/contract` 的路径依赖，所以 CI 里必须整份 checkout。

范围、事件、SHA 和制品策略回归复用 CI 的 `plan` 作业。纯版本 PR 只执行 `test_plan` 和 `test_release_meta`，常规范围继续执行完整脚本测试。可在隔离环境运行 `uv run --no-project python -m unittest discover -s scripts/ci -p 'test_*.py' -v`。回归使用临时 Git 仓库和制品夹具。

## DEA-558 审计口径

- 墙钟取工作流从创建到结束的时间，累计 runner 分钟取作业开始到结束的时长总和。两个并行工作流的墙钟取较长的一条。
- 同一次历史 main push，CI 用时 **8m33s 墙钟 / 24.43 runner 分钟**，测试包用时 **11m10s 墙钟 / 22.93 runner 分钟**。移除独立测试包工作流后，该次样本的反事实估算是 **2m37s 墙钟**和 **22.93 runner 分钟**减少。审计样本累计 runner 分钟中位数为 **19.6**。[历史 CI](https://github.com/iiishop/BB/actions/runs/46293036651) · [历史测试包](https://github.com/iiishop/BB/actions/runs/46293036692)
- 历史 `v0.4.5` 用时 **10m28s 墙钟 / 46.37 runner 分钟**。单架构 Android CI 作业用时 **6m58s**，近期审计值为 **6.9 runner 分钟**。净收益需扣除移入正式打包的测试与 arm64 检查，并由候选在目标 runner 实测墙钟及累计耗时。[历史正式 tag](https://github.com/iiishop/BB/actions/runs/46353109349)

服务端基线在本地 Arch Linux x86_64、Python 3.13.15 和锁定依赖下用 `uv run --locked pytest -q --durations=30` 跑完 669 例，墙钟 **571.97s**。历史 CI 的 JUnit 记录 **467.83s**，其中联邦离线恢复用例 **40.59s**，本地同一用例 **41.13s**。联邦恢复和部署回滚用例仍走真实进程与状态收敛。

锁等待优化用 `pytest -q tests/test_storage_locks.py -k 'commit_busy or transient_message' --durations=0`，在同一环境交替运行基线与候选各八次，比较 pytest call 时长中位数。

| 用例 | 基线 | 候选 | 同步条件 |
| --- | ---: | ---: | --- |
| `test_commit_busy_retries_same_body_and_expiry_rolls_back` | 0.22s | 0.17s | SQLite trace 到达 COMMIT |
| `test_transient_message_lock_and_unknown_response_replay` | 1.02s | 0.88s | 八个请求到达写事务边界 |

Flutter 普通测试在 Linux x86_64、Flutter 3.47.9 / Dart 3.13.7 下使用默认并发和 `flutter test --reporter json` 测量。全套单轮墙钟从 **228.752s** 降到 **214.543s**，两轮均为 1,316 通过和 35 个既有 opt-in 跳过。Space 草稿文件用测试时钟触发真实防抖，三轮墙钟中位数 **8.366s → 5.962s**。A7 通知分页等待可见控件和请求阻塞点，四例单轮 **36.556s → 31.884s**。GitHub Actions 上的候选耗时需在目标 runner 单独测量。[Flutter 测量提交](https://github.com/iiishop/BB/commit/4133708ed80f703db50a01d599bbf6270fe02fc0)

## 发布产物

| 产物 | runner | 文件名 |
| --- | --- | --- |
| Ubuntu / 通用 | ubuntu-latest | `bb_<ver>_amd64.deb`、`bb-<ver>-linux-x86_64.tar.gz` |
| Fedora / RHEL | ubuntu-latest（`apt install rpm`） | `bb-<ver>-1.x86_64.rpm` |
| Arch | `archlinux:latest` 容器 | `bb-bin-<ver>-1-x86_64.pkg.tar.zst` |
| Windows | windows-latest | `bb-<ver>-windows-x64.zip`（自带 LGPL FFmpeg + 许可/声明） |
| macOS | macos-latest | `bb-<ver>-macos.zip` |
| Android | ubuntu-latest + JDK 17 | `bb-<ver>-android-{arm64-v8a,armeabi-v7a,x86_64}.apk`、`bb-<ver>-android.aab` |

APK 按 CPU 架构拆分（`--split-per-abi`）：整包会把三个架构的 `libflutter.so` +
`libapp.so` 一起塞进去，54MB 里大约三分之二是目标设备用不到的那两个架构。单架构包
16–21MB，64 位设备装 `arm64-v8a`，老 32 位设备装 `armeabi-v7a`。上架仍然用 `.aab`。

打包脚本在 `scripts/ci/`，可以脱离 CI 单跑：

```bash
# deb + rpm（本机有 dpkg-deb / rpmbuild 才对应产出）
bash scripts/ci/package-linux.sh --bundle <flutter linux bundle 目录> \
  --out dist --version 0.2.0 --deb --rpm

# Arch 包（要在 Arch 环境，非 root 用户跑 makepkg）
bash scripts/ci/package-arch.sh --bundle <bundle> --out dist --version 0.2.0

# Windows：下载并校验固定源码 → MSYS2 自建最小 FFmpeg → 打包/检查/无系统 FFmpeg 冒烟
python scripts/ci/fetch_ffmpeg_sources.py --dest .ffmpeg-src
bash scripts/ci/build_ffmpeg_windows.sh --sources .ffmpeg-src --dest client/windows/ffmpeg
python scripts/ci/package_windows.py \
  --bundle client/build/windows/x64/runner/Release \
  --out dist --version 0.2.0 \
  --expected-ffmpeg-sha256 "$(grep '^ffmpeg_exe_sha256=' client/windows/ffmpeg/BUILD-MANIFEST.txt | cut -d= -f2)"
```

Windows 包不再依赖用户 PATH：`client/windows/CMakeLists.txt` 把暂存的
`windows/ffmpeg/` 安装进 release bundle（Release 缺失即失败），运行时
`resolveFfmpegExecutable()` 从应用目录解析。FFmpeg 由 `scripts/ci/ffmpeg_pins.py` 固定的源码
（FFmpeg 8.1.3 + zlib 1.3.1）在 CI 中自建，关闭 GPL/nonfree 与外部库；打包入口同时校验
`BUILD-MANIFEST.txt` 与构建输出的期望哈希，拒绝被改变/复用的旧暂存。固定版本/哈希/许可与
测试包说明见
`client/docs/dea477-windows-package.md`。PR 触发的 `Windows test package` 工作流会上传
`bb-windows-test-package` artifact；`release.yml` 的 Windows 作业复用同一脚本。

两个脚本都只打包不编译，`--bundle` 指向 `flutter build linux --release` 产出的那个 `bundle/` 目录。payload 统一装到 `/opt/bb/`，`/usr/bin/bb` 是指向它的相对符号链接，`/usr/share/applications/bb.desktop` 提供菜单入口。

## 已知缺口（不是 bug，是还没做）

1. **版本重置和升级边界**：本次 `0.2.0+1` → `0.0.1+2`，Android 构建号递增但展示版本降低；Linux 包是降级。未做真机覆盖安装，详见 [Release notes](RELEASE-NOTES.md)。
2. **`client/macos` 目录不存在**。macOS 作业第一次会在 runner 上 `flutter create --platforms=macos` 生成脚手架，然后打包。这条缝应该补上：生成一次、提交进仓库，否则每次构建都在赌 Flutter 模板版本。
3. **apk 用的是仓库自带的 debug keystore**（`client/android/debug.keystore`，密码 `android`）。可以安装，不能上架。真签名要改 `client/android/app/build.gradle.kts` 读 `key.properties`，并把 keystore 放 Secrets，属于产品侧改动。
4. **macOS 未签名未公证**。产物会被 Gatekeeper 拦，用户需要右键打开。公证需要 Apple Developer 账号（99 美元/年）和 `notarytool` 凭据。
5. **Windows 未做 Authenticode**，首次运行会弹 SmartScreen。EV 证书要钱，开源项目通常不签。
   Windows 包内置从固定源码自建的 LGPL FFmpeg（FFmpeg 8.1.3 + zlib 1.3.1；版本/哈希/许可/源码
   提供方式见 `client/docs/dea477-windows-package.md`）。若改变源码、configure 或引入外部库，
   必须重新核实许可、PE 依赖与源码提供义务，不能沿用旧结论。
6. **Arch 只出二进制包，没出 AUR 提交物**。AUR 只收 PKGBUILD 文本，要上 AUR 得单独建仓库、把 `PKGBUILD` + `.SRCINFO` 推上去。现在这个 `.pkg.tar.zst` 只能本地 `pacman -U` 装。
7. **服务端没有打包**。`server/` 目前是 `uv run` 起的 Python 服务，真要分发应该出 Docker 镜像或 systemd 单元，这条不在本次范围里。

## 需要的 Secrets

现在一个都不需要（全平台用默认凭据能出包）。将来补签名才需要：`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD`、`ANDROID_STORE_PASSWORD`；macOS 侧 `MACOS_CERT_P12`、`MACOS_CERT_PASSWORD`、`APPLE_ID`、`APPLE_TEAM_ID`、`APPLE_APP_PASSWORD`。


## DEA-479 更新回归（现有作业）

共享下载/版本/安全门回归在默认 Flutter 测试中。Windows package 与 Release 的
Windows 作业在打包后从实际 ZIP 提取 `bb_updater.exe`，执行
`python -m unittest discover -s scripts/ci -p test_windows_updater.py -v`
（`BB_UPDATER_PACKAGE_DIR=dist`）。不新增 job、不重复安装 Flutter/FFmpeg。
这组测试在非 Windows 明确 skip；本机未测原生耗时，不承诺成本节省。
普通 CI 的 Android arm64 构建作业上传可安装 artifact，正式 tag 的 arm64 安装包由 Android 打包作业上传。
机制、事务崩溃窗口与人工恢复入口见 `client/docs/dea479-update-mechanism.md`。
