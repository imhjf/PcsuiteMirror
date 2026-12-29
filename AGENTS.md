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
  已改成目标版本（tag 触发除外）。`scripts/release.sh` 仍是上游本机配置，不适用于 fork CI。

## 通知过滤功能（feat/phone-notification-filters）

- 手机通知 FFI 五列为 `appName\ttitle\tcontent\tpackageName\tpendingIntentId`，
  解析在 `Sources/PhoneNotificationFilter.swift` 从尾部取包名和 Int64 ID（兼容正文含 Tab）。
- 规则优先级：总开关 → 始终屏蔽黑名单（`package:`/`name:` key）→ Mac 客户端运行中自动忽略
  （默认开，内置微信 Android `com.tencent.mm` ↔ Mac `com.tencent.xinWeChat` 精确 bundle id
  匹配，禁用前缀匹配以免 IPCHelper 误判）→ 正常转发。
- 去重只做 2 秒极短窗口内的完全同项去重（`PhoneNotificationDeduplicator`，键为
  package/appName + title + body + pendingIntentId）：手机有时会在控制 WS 上把同一条
  通知毫秒级推两遍；窗口外的「1个联系人发来1条消息」相同文案不拦截，避免误吞新消息。
