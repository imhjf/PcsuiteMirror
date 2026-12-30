# PcsuiteMirror (imhjf fork)

This checkout works on fork `https://github.com/imhjf/PcsuiteMirror` (git remote
`fork`); upstream is `PcsuiteMirror/PcsuiteMirror` (remote `origin`). Feature
branch so far: `feat/phone-notification-filters`.

## Fork 发版与 Sparkle 更新（坑点备忘）

- 更新源 `SUFeedURL`（`Config/Info.plist`）指向 fork 的
  `https://raw.githubusercontent.com/imhjf/PcsuiteMirror/main/appcast.xml`，
  `scripts/release.sh` 里的 `GH_REPO="imhjf/PcsuiteMirror"` 必须与之保持一致。
- **版本号两层含义**：Sparkle 判断是否“有新版”比的是**构建号**
  （`<sparkle:version>` = `CURRENT_PROJECT_VERSION`，纯整数，同步上游 0.2.0 后为 18），
  必须严格大于已安装版本的 build；`MARKETING_VERSION` 只是显示用
  `<sparkle:shortVersionString>`，与上游版本号对不齐完全不影响。
- **`MARKETING_VERSION` 支持三段 `X.Y.Z` 或四段 `X.Y.Z.W`**（`release.sh` 已放宽）。
  四段如 `0.19.0.1` 合法可用；`CURRENT_PROJECT_VERSION` **绝不要写成点分版本号**，
  保持纯整数——`release.sh` 用 `sed` 提取数字并 `$((current_build + 1))` 自动递增。
- **合并上游代码时的最大坑**：上游每次发版会往 `appcast.xml` 顶部插入 `<item>`，
  下载地址指向上游 Releases。一旦把上游 `appcast.xml` 合进 fork，本 fork 客户端
  会从自己的 feed 里读到上游条目（虽因密钥不同验签失败，但会干扰更新提示）。
  同步上游遇 `appcast.xml` 冲突时用 `git checkout --ours appcast.xml` 保留自己的 feed。
- **EdDSA 签名密钥（已切换为 fork 自己的密钥对）**：`Config/Info.plist` 的
  `SUPublicEDKey` 已换成 fork 自有的公钥；对应私钥存在 GitHub 仓库 Secret
  `SPARKLE_EDDSA_PRIVATE_KEY`（本地备份在 `~/.config/pcsuitemirror/eddsa-private-key.txt`，
  切勿提交进仓库）。由于公钥已更换，旧公钥客户端不会接受新私钥签的包，且原
  `/Applications` 包是上游 Team ID `T8F5T6HKG8` 签名——必须手动安装一次新构建后，
  后续才能走 Sparkle 自动更新。
- **GitHub Action 发版（方案 B，当前推荐）**：`.github/workflows/release.yml`（「Release (Sparkle)」）。
  触发方式（**已移除 `v*` tag push 自动触发**，防止本地 `release.sh` 推 tag 与 CI 双发撞车）：
  ① `main` 上 `MARKETING_VERSION` 发生变化（普通代码 push 不触发，忽略
  `release:`/`appcast:` 开头提交，且 GITHUB_TOKEN 推送本身不会再触发 workflow）；
  ② 手动 `workflow_dispatch`（可留空用当前 `MARKETING_VERSION`）。自动构建 Rust 核心和 Release 包 → ad-hoc 签名（未 Apple 公证）
  → zip + DMG → 构建号 `CURRENT_PROJECT_VERSION` 自动 +1 → 推回 `main`、打/用 tag、发
  GitHub Release 到 `imhjf/PcsuiteMirror` → 用 Secret 私钥 `sign_update --ed-key-file -`
  签名并更新 `appcast.xml`。发版前请确保本地/远端 `project.yml` 的 `MARKETING_VERSION`
  已改成目标版本（CI 发版或手动 workflow_dispatch 也要求版本号合规且 tag 不存在）。
- **本地脚本发版（`scripts/release.sh`，固定证书签名，避免更新后权限失效）**： `./scripts/release.sh <X.Y.Z>`
  在本地编 `../pcsuite-rs` + Release 包 → 固定证书内向外签 Sparkle 再签 App（不需要苹果公证；强制要求
  固定代码签名证书，找不到就 pre-flight 退出、绝不退回 ad-hoc）→ zip + DMG →
  构建号 +1、commit/tag/push 到 `origin` 的 `main` → 发到 `imhjf/PcsuiteMirror` Release → 用私钥
  `sign_update --ed-key-file -` 签名并更新 `appcast.xml`。私钥读取顺序：`SPARKLE_EDDSA_PRIVATE_KEY`
  环境变量 > `$SPARKLE_EDDSA_KEY_FILE` > `~/.config/pcsuitemirror/eddsa-private-key.txt`（与钥匙串无关）。
  代码签名证书用 `CODESIGN_IDENTITY`（名称或 SHA-1，默认 `PcsuiteMirror Local Sign`）或
  `SIGN_CERT_P12` / `SIGN_CERT_P12_PASSWORD` 导入（自签根证书 CA:TRUE 的 P12 导入后可能不被
  `security find-identity` 配对，推荐 Keychain Access 直接建或用 CA:FALSE + codeSigning 的 P12）。
  跨机发版务必共用**同一个**证书，TCC 权限才跨版本继承。
  必须在 `main` 分支、干净工作区上跑；`--dry-run` 只本地打包并还原 `project.yml`（用事前快照还原，
  不会冲掉原有本地改动），不推送；`--no-rust` 跳过 Rust 编译。资产文件名带构建号
  （`PcsuiteMirror-<ver>-b<build>.zip`）且上传不带 `--clobber`（同名碰撞报错而非覆盖），发版前会先 `git pull --rebase` 对齐远端再算 build；
  发版前会用 CryptoKit 核对私钥派生公钥 == `SUPublicEDKey`。重发已有 tag/release 加 `--overwrite`。

## 通知过滤功能（feat/phone-notification-filters）

- 手机通知 FFI 五列为 `appName\ttitle\tcontent\tpackageName\tpendingIntentId`，
  解析在 `Sources/PhoneNotificationFilter.swift` 从尾部取包名和 Int64 ID（兼容正文含 Tab）。
- 规则优先级：总开关 → 始终屏蔽黑名单（`package:`/`name:` key）→ Mac 客户端运行中自动忽略
  （默认开，`DesktopAppStatus` 先按内置对应表精确匹配 bundle id，再对普通 GUI 应用按应用名/别名精确匹配（不做 Android 包名末段弱匹配，避免 `...photos` 误撞 Apple Photos；`shouldForward` 走
  `isDesktopRunning` 闭包）→ 正常转发。
- 屏蔽列表默认展示常用应用预设（`PhoneNotificationFilter.presetApps`，未勾选不屏蔽），
  收到其他应用首条通知后自动并入 `knownNotificationApps` 置顶展示；名称走本地化 key。
- 去重只做 2 秒极短窗口内的完全同项去重（`PhoneNotificationDeduplicator`，键为
  package/appName + title + body + pendingIntentId）：手机有时会在控制 WS 上把同一条
  通知毫秒级推两遍；窗口外的「1个联系人发来1条消息」相同文案不拦截，避免误吞新消息。

## 超级剪贴板生命周期与 Rust fork pin（fix/clipboard-recovery）

- **Rust 依赖来源与 pin**：本仓库 `project.yml` 通过 `$(PROJECT_DIR)/../pcsuite-rs` 链接本地 Rust
  静态库与生成桥接。剪贴板修复在 fork `https://github.com/imhjf/pcsuite-rs` 分支
  `main` 上，当前已验证 commit 完整 SHA 为
  `2b25cd0162834760310eb42a610d68170cc5d496`。`.github/workflows/release.yml` 和
  `build-debug.yml` 均 clone `imhjf/pcsuite-rs` 并在 `build-macos.sh` 前 `checkout` 该 SHA。
  本地编译 `../pcsuite-rs` 时也请切到该分支/commit，并确保 `cargo`/`rustc` 在 `PATH`
  （如 `/opt/homebrew/bin`）。修改 Rust 后需在 Rust 仓库跑 `cargo build -p pcsuite-ffi`
  重新生成 `crates/pcsuite-ffi/generated/` 下的 `.swift`/`.h` 并随 Rust 分支提交。
- **`disable_clipboard` vs `graceful_disconnect`（严禁混用）**：
  - `s.disable_clipboard()`：只关闭剪贴板功能（停止并 `await` 8904 监听、恢复监督、watcher 等任务，释放
    8904/5679 端口，状态置 `off`），**绝不发送 `"close"`**。用于 `setClipboard(enabled:false)`，幂等。
  - `s.graceful_disconnect()`：整会话优雅断开，向共享控制 WS 发送字面量 `"close"` 并做有界等待（最长约
    800ms 等写完成回执）。**`SessionController.teardownLocked()` 必须调用它**，不能换成
    `disable_clipboard()`——否则手机端收不到整会话下线清理，残留 vdfs 注册会导致下次连接剪贴板失效。
  - `s.stop_clipboard()` 仅为兼容保留的旧别名（委托给 `graceful_disconnect`），新代码不要再用它关剪贴板开关。
  - `s.enable_clipboard(recv, send)`（`throws`）：Rust 侧幂等，同方向重复调用为 no-op，仅切方向复用 8904
    监听与 PC key/iv 且不重发 `startup`。运行期 8904 掉线由 Rust 单实例恢复监督任务自动重握手（防抖 5s、
    15s/60s/5min 退避冷却、Up 满 60s 重置预算），Swift **不要**加默认整会话重连看门狗。

## 从上游同步代码 Checklist（每次 merge 上游前逐项核对）

> 本机/CI 注意远端命名：AGENTS 上方旧文把上游叫 `origin`、fork 叫 `fork`；部分本地 clone 里
> `origin` 是 fork（`imhjf/*`），`upstream` 才是上游（`PcsuiteMirror` 组织）。操作前先 `git remote -v` 确认。
> 代码级合并完成后，必须做真实编译和测试验证——`bash -n`、XML 格式检查通过不代表行为正确。

### 0. 准备与顺序
- [ ] 两个仓库工作区都干净；确认远端指向正确（`origin` = fork，`upstream` = 上游组织）。
- [ ] **先同步 `pcsuite-rs`**：在 `pcsuite-rs` 合并 `upstream/main`（用 merge commit，不要 rebase/reset 丢掉 fork 提交），测试通过后 **push 到 fork 的 `main`**，记下合并后的完整 commit SHA。
- [ ] 再同步 `PcsuiteMirror`：合并 `upstream/main`，处理冲突时按下面清单取舍。

### 1. `PcsuiteMirror` 冲突取舍（不可被上游覆盖的 fork 定制）
- [ ] `appcast.xml`：冲突时以 `--ours` 为底，但**不能止于 `--ours`**——合并后（包括无冲突自动合并的情况）必须检查**所有** `<enclosure url=...>` 都指向 `imhjf/PcsuiteMirror`、签名都是 fork 私钥签的，`<link>` 指向 fork。上游 `<item>` 绝不能留在 feed 里（指向 `PcsuiteMirror/PcsuiteMirror` Releases、用上游密钥签名）。注意 `release.sh` 只会替换同版本条目，不会自动清理历史旧版本，需要清理时手动维护。
- [ ] `project.yml`：**按字段合并，不要整文件取 `--ours`**（否则会丢上游新增的依赖、链接参数、资源和构建配置）。仅保留 fork 的 `CURRENT_PROJECT_VERSION`（纯整数，不取上游更小的 build 号）；`MARKETING_VERSION` 若被抬高需先核对 `.github/workflows/release.yml` 触发规则（CI 会在 `main` 的 `MARKETING_VERSION` 变化且非 `release:`/`appcast:` 提交前缀时触发发版，若远端 tag 已存在会报错）。
- [ ] `scripts/release.sh`：以 fork 版为基线，用 `git diff $(git merge-base HEAD upstream/main)..upstream/main -- scripts/release.sh scripts/insert_appcast_item.py` 审查上游增量再逐段决定是否合入；重点核对 `insert_appcast_item.py` 的 marker 和参数个数/顺序兼容性。不要整文件替换成上游的 Developer ID 公证版；合并后除 `bash -n` 外，要验证 `--dry-run`、签名私钥格式和 appcast 去重逻辑。
- [ ] `Config/Info.plist`：确认 `SUFeedURL` 是 fork 的 raw 地址，`SUPublicEDKey` 是 fork 公钥；并核对它与发版用私钥派生出的公钥一致（签名自验通过 ≠ 客户端能验签）。
- [ ] `.github/workflows/release.yml` 与 `build-debug.yml`：保留 fork 自己的发版/调试工作流，不要被上游 workflow 覆盖。同时留意 `release.yml` 用的 `macos-13` runner 和签名方式（CI 是 ad-hoc/CI 签名，与本地固定证书签名不同，两者产物不要混着发）。
- [ ] 检查 fork 图标资源、双语本地化（en/zh-Hans 等）、设置页入口、菜单栏“取消锁屏”项、`AppModel` 回调和 FFI 断开原因映射是否都在，**不能只检查新增文件是否存在**（防上游重构同名代码时静默丢失调用）。
- [ ] Fork 特有功能逻辑不被回退：通知五列尾部解析（兼容正文含 Tab）、黑名单优先级、2 秒同项去重窗口、Mac 客户端运行过滤、`disable_clipboard` vs `graceful_disconnect`（`teardownLocked()` 必须调 `graceful_disconnect()`，关剪贴板开关只能调 `disable_clipboard()`，Swift 侧不加默认整会话重连看门狗）。

### 2. `pcsuite-rs` 冲突取舍与 Rust 特有文件
- [ ] 保留 fork 的 **`spawn_clipboard_supervisor` 恢复架构**（单实例协调、5s 防抖、15s/60s/5min 退避、Up 满 60s 重置预算、取消/死亡中断等待）和 `ClipboardRuntime` 托管，不要退回上游的 `clip_handshake` + `self.tasks.push` 旧结构；保留 PC→手机短文本优先走控制 WS 的路径（用 `send_acked`：收到写完成 ack 才标 `last_text`；ack 被丢弃代表明确写失败则当轮回退 8904；ack 超时结果未知时不发 8904 以免双发，仅 `mark` 6s 冷却后再试，勿退回只入队的 `control.send`）。
- [ ] `disable_clipboard` vs `graceful_disconnect` 语义保持分离；关剪贴板不发送整会话 `"close"`，整会话下线由 `teardownLocked()` 走 `graceful_disconnect()`。
- [ ] 上游修复（如 8903 vdfs 断连帧）移植进 supervisor 时，保持现有 `RoundOutcome::RelayTimeout` 区分：**只对“握手成功但 8904 回连超时且仍未 Up”触发 8903**（`RoundOutcome::Failed` 无回复不触发），且 reset 期间能响应 Up/dead/cancel 并带 5s 整体超时；非 USB 才传 `vdfs_reset_host`。同时检查 `run_8904_conn` 的 writer `JoinHandle` 不被二次 `await`（writer 先退出已消费结果，`writer_reaped` 防重复 poll panic）。
- [ ] `Cargo.toml` / `Cargo.lock` 冲突解决后检查关键依赖特性不丢（如测试用的 `socket2`、Tokio `test-util`），运行 `cargo test --workspace --locked` 验证。
- [ ] **FFI 桥接产物**：若 Rust FFI 签名有变化，在 `pcsuite-rs` 跑 `cargo build -p pcsuite-ffi --locked`，按 `crates/pcsuite-ffi/build.rs` 重新生成并审查**全部被 git 跟踪的** `crates/pcsuite-ffi/generated/` 下 `.swift` / `.h` 变更，随 Rust 分支提交并 push；绝不要手工拼接冲突后的生成文件。

### 3. 合并后编译与回归验证（用最终 pin 真编，禁止 `--no-rust` 走过场）
- [ ] 确认 `release.yml`、`build-debug.yml` 和 `AGENTS.md`（Rust fork pin 一节）三处 pin 的完整 SHA 全部更新为刚 push 的 `pcsuite-rs` 合并提交 SHA。顺序：**先 push `pcsuite-rs`，再改 pin 并 push `PcsuiteMirror`**。
- [ ] 在本地切到该最终 pin 的 `pcsuite-rs` 跑 `build-macos.sh`，随后在 `PcsuiteMirror` 跑 `xcodegen generate`、解析 SPM，编译 unsigned Debug 和 Release（确认 `project.yml` 引用的生成 `.swift` 与静态库 `libpcsuite_ffi.a` 一致）。**不要用 `--no-rust` 去验证新 Rust SHA。**
- [ ] Rust 回归测试重点覆盖：8904 writer 先失败的清理路径、控制队列满/拥堵、无 SHADOW 回复时不发 8903、8903 reset 期间发生 Up/dead/cancel 的竞态、USB 不发 8903、方向从双向切到仅发送后不再写入手机图片。（现有 supervisor 测试多传 `vdfs_reset_host=None`，需补覆盖实际 8903 分支。）
- [ ] Swift 回归覆盖：通知正文含 Tab、超长 ID 与 2 秒去重窗口、Mac 同名应用误判（如 Google Photos 包名尾段 `photos` 撞上 Apple Photos）、黑名单持久化、手动断开 vs 掉线触发的自动锁屏与活跃保护、重连取消锁屏、连接中切换剪贴板开关与收发方向。

### 4. 发布一致性与收尾防漏
- [ ] **保持本地/CI 发布入口互不撞车**：`release.yml` 已移除 `v*` tag push 自动触发（本地 `release.sh` 会自己推 tag 并发 Release，避免 CI 并发重发）。同步上游时不要把 tag push 触发加回来；CI 发版仅用 `workflow_dispatch` 或 `main` 的 `MARKETING_VERSION` 变更。
- [ ] 发版前核对：两仓 HEAD 与 CI/文档中的 pin 一致、`main` 与远端同步；发版后核对远端 zip 的实际字节数、Ed25519 签名、`appcast.xml` 的 `<sparkle:version>`、tag 指向、包内 App 的真实 `CFBundleVersion` 五者一致，并确认 `appcast.xml` 只有一条对应新版本的 `<item>`。
- [ ] 重发已有版本用 `./scripts/release.sh <版本> --overwrite`（脚本会生成带新 build 号的不可变资产名，先传新资产再发布 appcast，中途失败不会弄坏旧 feed 引用的旧 zip）。仍禁止手动 `gh release upload --clobber` 覆盖同名资产而不更新 appcast；若历史同名 URL 被动过，必须核对远端 zip `length`/签名与 feed 的 `sparkle:edSignature` 配对。
- [ ] 推完 appcast 后 `raw.githubusercontent.com` 有约 5 分钟 CDN 缓存（可看响应头 `x-cache` 是否为 MISS 判断是否回源），验证更新时重启 App 再点“检查更新”。
