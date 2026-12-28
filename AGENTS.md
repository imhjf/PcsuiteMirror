# PcsuiteMirror (imhjf fork)

This checkout works on fork `https://github.com/imhjf/PcsuiteMirror` (git remote
`fork`); upstream is `PcsuiteMirror/PcsuiteMirror` (remote `origin`). Feature
branch so far: `feat/phone-notification-filters`.

## Fork 发版与 Sparkle 更新（坑点备忘）

- 更新源 `SUFeedURL`（`Config/Info.plist`）指向 fork 的
  `https://raw.githubusercontent.com/imhjf/PcsuiteMirror/main/appcast.xml`，
  `scripts/release.sh` 里的 `GH_REPO="imhjf/PcsuiteMirror"` 必须与之保持一致。
- **版本号两层含义**：Sparkle 判断是否“有新版”比的是**构建号**
  （`<sparkle:version>` = `CURRENT_PROJECT_VERSION`，纯整数，当前上游为 17），
  必须严格大于已安装版本的 build；`MARKETING_VERSION` 只是显示用
  `<sparkle:shortVersionString>`，与上游版本号对不齐完全不影响。
- **`MARKETING_VERSION` 支持三段 `X.Y.Z` 或四段 `X.Y.Z.W`**（`release.sh` 已放宽）。
  四段如 `0.19.0.1` 合法可用；`CURRENT_PROJECT_VERSION` **绝不要写成点分版本号**，
  保持纯整数——`release.sh` 用 `sed` 提取数字并 `$((current_build + 1))` 自动递增。
- **合并上游代码时的最大坑**：上游每次发版会往 `appcast.xml` 顶部插入 build 号更大的
  `<item>`，下载地址指向上游 Releases。一旦把上游 `appcast.xml` 合进 fork，本 fork
  客户端会从自己的 feed 里读到上游更新；且 `SUPublicEDKey` 目前仍是**原作者公钥**，
  验签会通过上游安装包，把客户端“更新”回未定制的上游版本。同步上游遇 `appcast.xml`
  冲突时用 `git checkout --ours appcast.xml` 保留自己的 feed。
- **EdDSA 签名密钥**：`release.sh` 发布时要求本机钥匙串里的 EdDSA 私钥与
  `SUPublicEDKey` 匹配。当前公钥属于原作者（`.claude/skills/release-app/SKILL.md`
  里写的 "Never generate a new key" 仅对上游成立）。如果要在 fork 里真正签发并发布
  自己的 Release，需要先用 Sparkle `generate_keys` 生成自己的密钥对并替换
  `SUPublicEDKey`（替换前已安装的旧公钥客户端不会自动接受新密钥签的包）。

## 通知过滤功能（feat/phone-notification-filters）

- 手机通知 FFI 五列为 `appName\ttitle\tcontent\tpackageName\tpendingIntentId`，
  解析在 `Sources/PhoneNotificationFilter.swift` 从尾部取包名和 Int64 ID（兼容正文含 Tab）。
- 规则优先级：总开关 → 始终屏蔽黑名单（`package:`/`name:` key）→ Mac 客户端运行中自动忽略
  （默认开，内置微信 Android `com.tencent.mm` ↔ Mac `com.tencent.xinWeChat` 精确 bundle id
  匹配，禁用前缀匹配以免 IPCHelper 误判）→ 正常转发。
- 去重只做 2 秒极短窗口内的完全同项去重（`PhoneNotificationDeduplicator`，键为
  package/appName + title + body + pendingIntentId）：手机有时会在控制 WS 上把同一条
  通知毫秒级推两遍；窗口外的「1个联系人发来1条消息」相同文案不拦截，避免误吞新消息。
