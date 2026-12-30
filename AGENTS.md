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
  触发方式：① `main` 上 `MARKETING_VERSION` 发生变化（普通代码 push 不触发，忽略
  `release:`/`appcast:` 开头提交，且 GITHUB_TOKEN 推送本身不会再触发 workflow）；
  ② 推送 `v*` tag（tag 名去掉 `v` 作为版本号）；③ 手动 `workflow_dispatch`（可留空用当前
  `MARKETING_VERSION`）。自动构建 Rust 核心和 Release 包 → ad-hoc 签名（未 Apple 公证）
  → zip + DMG → 构建号 `CURRENT_PROJECT_VERSION` 自动 +1 → 推回 `main`、打/用 tag、发
  GitHub Release 到 `imhjf/PcsuiteMirror` → 用 Secret 私钥 `sign_update --ed-key-file -`
  签名并更新 `appcast.xml`。发版前请确保本地/远端 `project.yml` 的 `MARKETING_VERSION`
  已改成目标版本（tag 触发除外）。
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
  必须在 `main` 分支、干净工作区上跑；`--dry-run` 只本地打包并还原 `project.yml`，不推送；`--no-rust`
  跳过 Rust 编译（用已编好的 `target/release/libpcsuite_ffi.a`）。

## 通知过滤功能（feat/phone-notification-filters）

- 手机通知 FFI 五列为 `appName\ttitle\tcontent\tpackageName\tpendingIntentId`，
  解析在 `Sources/PhoneNotificationFilter.swift` 从尾部取包名和 Int64 ID（兼容正文含 Tab）。
- 规则优先级：总开关 → 始终屏蔽黑名单（`package:`/`name:` key）→ Mac 客户端运行中自动忽略
  （默认开，`DesktopAppStatus` 先按内置对应表精确匹配 bundle id，再对普通 GUI 应用按应用名、
  Android 包名末段 token 匹配，排除 android/client/mobile/app 等泛词；`shouldForward` 走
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
  `88e319d60d311b7d5e3fb32325d9e53d8178d8a7`。`.github/workflows/release.yml` 和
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

### 0. 准备与顺序
- [ ] 两个仓库工作区都干净；确认远端指向正确（`origin` = fork，`upstream` = 上游组织）。
- [ ] **先同步 `pcsuite-rs`**：在 `pcsuite-rs` 合并 `upstream/main`（用 merge commit，不要 rebase/reset 丢掉 fork 提交），跑 `cargo test --workspace` 通过后 **push 到 fork 的 `main`**，记下合并后的完整 commit SHA。
- [ ] 再同步 `PcsuiteMirror`：合并 `upstream/main`，处理冲突时按下面清单取舍。

### 1. `PcsuiteMirror` 冲突取舍（不可被上游覆盖的 fork 定制）
- [ ] `appcast.xml`：**保留 fork 自己的版本**（`git checkout --ours appcast.xml`）。绝不接受上游 `<item>`（指向 `PcsuiteMirror/PcsuiteMirror` Releases、用上游 EdDSA 密钥签名，混进来会干扰更新或验签失败）；`<link>` 与条目下载链接应保持 `imhjf/PcsuiteMirror`。平时条目只保留当前有效版本。
- [ ] `project.yml`：`CURRENT_PROJECT_VERSION` **用 fork 的（`--ours`），绝不被上游更小 build 号覆盖**；`MARKETING_VERSION` 若被上游抬高，推 `main` 前检查 `.github/workflows/release.yml` 的触发条件（`MARKETING_VERSION` 变化或 `v*` tag 会触发 CI 发版；若 tag 已存在 CI 的 check 会拦截，确认符合预期再 push）。
- [ ] `scripts/release.sh`：**保留 fork 的（`--ours`）**——固定证书签名（`PcsuiteMirror Local Sign`）、不公证、`--no-rust`、以及 `--overwrite` / 上传前预签名并校验 appcast / 同版本去重逻辑都在 fork 版里。上游版是 Developer ID + 公证脚本，直接采用会丢定制。若上游有真正新功能，单独 cherry-pick 进来并跑 `bash -n scripts/release.sh`。
- [ ] `Config/Info.plist`：确认 `SUFeedURL` 仍是 `https://raw.githubusercontent.com/imhjf/PcsuiteMirror/main/appcast.xml`，`SUPublicEDKey` 仍是 fork 公钥（未被上游覆盖）。
- [ ] `.github/workflows/release.yml` 与 `build-debug.yml`：**保留 fork 自己的发版/调试工作流**，不要被上游 workflow 覆盖。
- [ ] Fork 特有功能文件不要被误删/回退：手机通知过滤（`Sources/PhoneNotificationFilter.swift`、去重器、黑名单预设）、断开会话自动锁屏、剪贴板开关与 `graceful_disconnect` 解耦（`teardownLocked()` 必须调 `graceful_disconnect()`，关剪贴板开关只能调 `disable_clipboard()`，Swift 侧不加默认整会话重连看门狗）。

### 2. `pcsuite-rs` 冲突取舍（剪贴板核心）
- [ ] 保留 fork 的 **`spawn_clipboard_supervisor` 恢复架构**（单实例协调、5s 防抖、15s/60s/5min 退避、Up 满 60s 重置预算、取消/死亡中断等待），不要退回上游的 `clip_handshake` + `self.tasks.push(tokio::spawn(...))` 旧结构。
- [ ] 保留 fork 的 `ClipboardRuntime` 托管与 `disable_clipboard` / `graceful_disconnect` 分离语义，以及 PC→手机短文本优先走控制 WS `CLIPBOARD_TEXT` 的逻辑。
- [ ] 上游的新修复（如 8903 vdfs `reset_phone_vdfs` 断连帧清理）**移植进 supervisor 的失败重试分支**（`RoundOutcome::Failed` 时、退避前执行，`vdfs_reset_host` 在非 USB 时传入），同时更新对应单测调用签名，最后 `cargo test --workspace` 全绿。

### 3. 合并后收尾（最容易漏）
- [ ] **更新 `pcsuite-rs` pin 的完整 SHA**：把 `.github/workflows/release.yml`、`build-debug.yml` 和 `AGENTS.md`（上一节 Rust fork pin）里的旧 SHA 统一替换成刚 push 的合并后 SHA（否则 CI `checkout` 旧 pin，悄悄丢掉本次同步的 Rust 改动）。顺序：**先 push `pcsuite-rs`，再改 pin 并 push `PcsuiteMirror`**。
- [ ] 检查 `git status -sb` 两仓都与 `origin/main` 对齐、无遗留未推送的 release/appcast 半截提交。
- [ ] 若本次同步后需要发版：优先 `./scripts/release.sh <新版本号>`；重发已有版本必须加 `--overwrite`，不要手动 `gh release upload --clobber` 而不更新 `appcast.xml`。推完 appcast 后 `raw.githubusercontent.com` 有约 5 分钟 CDN 缓存，验证更新时重启 App 再点“检查更新”。
