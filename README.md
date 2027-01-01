<p align="center">
  <a href="https://github.com/BENZEMA216/rawmemory-connector-wechat">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="assets/rawmemory-connector-wechat-banner-dark.png" />
      <source media="(prefers-color-scheme: light)" srcset="assets/rawmemory-connector-wechat-banner-light.png" />
      <img src="assets/rawmemory-connector-wechat-banner.png" alt="WeChat Connector for Raw Memory — Unofficial Independent Community Plugin" width="100%" />
    </picture>
  </a>
</p>

<h1 align="center">rawmemory-connector-wechat</h1>

<p align="center">
  <strong>Independent, unofficial macOS WeChat 4.x connector plugin (<code>.rmplugin</code>) for <a href="https://github.com/rawmemory/raw-memory">Raw Memory</a>.</strong><br />
  基于 macOS 官方 ScreenCaptureKit / Apple Vision 内存级 OCR，与主项目物理隔离、默认 <code>local_only</code>。
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-brightgreen.svg" alt="MIT License" /></a>
  <a href="https://github.com/BENZEMA216/rawmemory-connector-wechat/releases"><img src="https://img.shields.io/github/v/release/BENZEMA216/rawmemory-connector-wechat?label=release" alt="Release" /></a>
  <img src="https://img.shields.io/badge/platform-macOS%2014%2B%20Apple%20Silicon-1f2937.svg" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/status-Unofficial%20Community%20Plugin-f59e0b.svg" alt="Unofficial Community Plugin" />
</p>

<p align="center">
  <a href="https://github.com/rawmemory">Raw Memory 组织</a> ·
  <a href="https://github.com/BENZEMA216/rawmemory-connectors-registry">社区插件目录</a> ·
  <a href="https://github.com/BENZEMA216/rawmemory-connectors">其它社区连接器</a> ·
  <a href="https://github.com/BENZEMA216/rawmemory-connector-wechat/releases">Releases 下载</a>
</p>

---

> **社区免责声明**：本仓库是独立社区维护的非官方 [Raw Memory](https://github.com/rawmemory/raw-memory) 连接器插件，与腾讯 / 微信及 Raw Memory 主项目无任何官方关联。实时采集使用 macOS 的 ScreenCaptureKit、Apple Vision 和辅助功能。开启补采后还会读取本机通知中心仍保留的微信条目。只处理用户选择的导出目录，不访问微信客户端数据库、不注入微信进程、不保存截图。

## 为什么独立分仓？
为了与 Raw Memory 主引擎实现彻底的风险与职责隔离：
- **Raw Memory 主程序**不包含任何微信代码、Bundle ID 或商标；
- 本连接器作为独立进程运行。实时事件走本机接口，补采和仅本机导入通过已安装的本机 Hub 运行环境完成。
- 用户按需从独立社区仓库自愿下载、独立授权、随时一键卸载。

## 支持能力
- **私聊 / 群聊**：Apple Vision 内存级 OCR + 绿气泡发送方识别 + 系统通知横幅流 + 会话永久合并
- **朋友圈 (`Moments`)**：独立动态切块与去重，严格默认 `local_only`（仅本机私密）
- **公众号文章 / 微信内置浏览器 (`WeChatAppEx`)**：向下滚动自动去重拼合完整长文
- **收藏 / 订阅号消息** + 可选 **视频号文案 / 微信小程序**
- **离线导出导入**：支持粘贴合并转发、WeFlow / Arkme / JSONL / CSV / TXT / ZIP

## 0.4.13 采样范围

### 仅本机补充

这三种来源需要开启个人全量模式。新记录锁定为 `local_only`，绑定本设备。实时聊天的共享设置不会扩大它们的可见范围。功能随插件运行，无需另装常驻服务。两个自动开关默认关闭。

| 来源 | 工作方式 | 如何核对 |
| --- | --- | --- |
| 可见会话列表摘要 | 需开启全会话自动收录。在微信主窗口位于前台时读取左侧未选中行，不切换会话。 | `sidebar_preview` 单独计数。记录观察时间和是否截断，不推断发言人。已识别出对应正文时跳过摘要。正文后来才出现时仍正常收录，核对时可区分已有正文和仅有摘要。 |
| 系统保留的通知 | 需开启全通知自动收录。启动、解锁、唤醒、通知订阅恢复时检查，正常运行中约每五分钟再查。 | 只检查近七天、已送达至少一分钟的普通文字，每轮最多新增 32 条。按系统送达时间保存。系统未保留、隐藏了正文或没有权限时无法补齐。 |
| 仅本机导入目录 | 在插件设置里单独选择目录，手动点击「导入普通文字（仅本机）」。 | 只接收能验证微信来源的普通文字。请勿将此目录再填入普通收件箱，后者有独立的共享设置。 |

列表里只写“昨天”或星期几时，核对使用对应日期的时间范围。摘要不会自动扩写成聊天正文。草稿会在拆分发言人前过滤。群里不同成员发了同样的文字时，优先核对发言人。通知和窗口随后提供的内容仍会独立核对，遇到截断、同名歧义或多个候选时不作唯一匹配。撤回消息本身不恢复，明确在撤回后送达且相隔超过一分钟的新消息仍可补采。

导入结果里的跳过数量按解析出的消息计算。文件损坏、目录不可读或达到本轮上限时，请核对导入提示和原文件。可读取的文件仍可完成导入，再次执行会跳过已保存的消息。

自动补充需要默认安装位置下的 Hub Python 运行环境。离开前台、侧栏被遮挡、标题不完整或有歧义时，可能读不到列表摘要。暂停和删除仍生效，凭证和媒体占位会跳过。升级时若系统要求重新授权，请在「隐私与安全性」中核对实际请求者。降级只切换程序版本，保留数据。撤销补采要另行操作，已编辑、重新授权或被引用的记录会保留。

### 群聊里的短暂缺失

**群名暂时没读到。** 助手结合独立窗口标题或主窗口选中行的图像摘要，核对前后两次读到的群名、同一窗口和至少两条可区分的普通消息。每次滚动都要能对上同样的两条消息。侧栏选中行的位置、头像和标题行也要稳定，预览文字不参与核对。中间最多暂存两帧，只在内存中保留最多 12 条、共 16 KiB 的候选文字，从上一次确认算起最多 10.5 秒。群名恢复并核对成功后，才把已滚出画面的文字补到本机。仍在屏幕上的消息以新画面为准。画面边缘的残句不会单独补成一条消息。切群、暂停、撤回提示、窗口变化或证据不足时放弃暂存。模糊但可疑的标点、截断和排除规则仍会拦截。

**群名明确，昵称暂时看不清。** 普通文字先按 `peer`（群成员未知）仅存本机。即使该群允许共享，未知成员的文字也不会自动共享。如果同一条气泡在连续画面里移动，助手会核对文字、位置、左右侧、头像图块以及上下文。只有能确认同一个气泡、头像一致且没有昵称冲突，才沿用之前读到的昵称，或用后来直接看清的昵称补全这次刚保存的记录。连续两次直接读到同一群名，且窗口标题或选中行能独立印证时，即使屏幕上只有一条足够独特的完整文字，也可以在小幅滚动中核对昵称。短回复可以跟随已经核实的画面，不能单独证明群名。头像只在内存中比较，不做人脸识别，也不建立联系人库。

补全沿用原记录编号和时间，保留原始版本及仅本机权限。助手只更新本次运行收到明确新增回执的消息，不会回写以前的历史。插件状态目录下的 `sender_revisions.json` 只存当天的去重摘要和控制文件变更摘要。这个文件只能阻止重复写入，无法授权修改。每天按 UTC 计算，最多保存 1,024 个标记。遇到服务繁忙时，助手会先复查暂停和权限状态，再用相同的记录编号重试一次。连接未建立时会撤销这次未发送的标记。若服务可能已保存记录但没有返回完整回执，助手会保留防重复写入的标记，发言人可能继续显示为未知。达到上限或摘要文件不可安全读写时，会报告 `sender_revision_unavailable`，避免改错记录。

### 其他识别规则

群名中的间隔号和反斜杠会影响会话归属。助手会在本机复核这些符号，过滤可确认的单色静音、置顶和通话按钮。对英文开头容易混淆的字形，助手只在局部像素与系统字体唯一匹配时纠正。仅靠图像复原的标点或字母不能授予共享权限。含这些字符的群聊可以在本机延续识别，前提是两次都读到相同群名，并且独立窗口标题或侧栏选中行也能对上。旧版的排除、仅本机和脱敏设置继续生效。通知按系统提供的标题独立核对。

诊断页所用的本机健康文件按进程累计标题未识别次数，区分空白、截断、未识别的图案、文字位置或质量异常、未读出文字、两次读数不一致和标点存疑。只记录次数，不保存截图、群名或昵称。一次未识别代表一次画面检查，无法据此推算漏了多少条消息。

群聊里，窗口和通知共用群标题的识别规则。群人数或静音图标变化时，会话编号保持不变。通知以当前横幅里的发言人信息为准。对方昵称即使叫 `self` 或「我」，也不会凭名字判成本人。该规则也适用于撤回提示。

宽窗口里，助手会把连续的标题文字放在一起识别。标题被截断，或遇到可能被识别引擎漏掉的图案时，助手会跳过这一帧，避免把消息归到另一个同名会话。个别含表情的群名因此可能漏收。通知仍按横幅提供的完整标题独立处理。

切入微信时窗口可能还在加载。助手立即检查一次，约 0.6 秒后复查，之后每 3 秒检查。切走或锁屏会取消定时检查。窗口不可见、采集暂停或权限不足时不会读取消息。新版本沿用本机设置，首次替换临时签名的助手时，系统可能要求重新授权录屏或辅助功能。

系统横幅中的单字母和单个表情符号可以作为会话名。屏幕识别仍会拒绝无法核实的单字符标题。助手会过滤隐藏预览、媒体占位和草稿标记，并跳过带有明确验证码提示的数字口令。聊天窗口和阅读页面共用标题时，助手会结合侧栏、气泡和文章控件判断。只有收到入库回执后，才将这一帧标为已处理。

导入历史时，脚本会核对你选定的导出目录和本人昵称。旧配置和新配置不一致时会提示先同步设置。已选择的目录失效时，脚本会报告不可用的目录数量，其他可用收件箱仍会检查。插件不会自动寻找其他聊天导出目录。

高窗口中，助手会单独读取标题栏和消息区，优先按横向分隔线划分两块区域。找不到分隔线时，中间留出一段不识别的区域。群名空白时按上面的连续画面规则检查，疑似乱码或命中排除规则时跳过。首条消息即使更靠左、恰好和已授权会话同名，也不能代替会话标题。自定义字体或极窄布局下，靠近边界的文字可能被跳过。

从其他构建切换前，请先核对全会话、全通知、文章和已授权名单。安装包不迁移历史记录的可见范围。

导入时，结构化导出可保留回复目标、撤回目标和附件类型。只有能够唯一定位到同一会话原消息的撤回通知才会限制原消息的可见性。没有目标编号的提示保留为提示。OCR 和通知里的同文、时间接近或标题相似都不能证明两条记录是同一条消息。助手对无法辨认的片段保留不确定性。

使用 `python3 scripts/sync_inbox.py --normalize-export` 可从标准输入检查一条虚构导出消息的清理结果。它会输出清理后的正文和元数据，勿在共享终端或自动日志中使用私人原文。不带此参数时，脚本要求本机 Workbench 提供完整回执，并只输出汇总数字和状态。

首次启用实时聊天前，先填写「指定收录的会话标题」。新配置默认关闭全会话、全通知和文章自动共享。既有配置中的明确选择会保留。配置文件现位于 `plugin_configs/rawmemory-connector-wechat.json`；若该文件尚不存在且存在旧版 `inbox/chat/chat_allowlist.json`，插件会在严格校验后原子复制迁移，损坏或非法配置将安全关闭采集且不会覆盖既有文件。只想收录指定聊天时，还应分别关闭朋友圈、内置浏览器、收藏、通知等独立开关。启用全收录后，未获单独授权的会话仍只存本机。排除列表优先。

指定会话、全会话或全通知开关只决定是否收录。实时消息和通知未获单独授权时保留在本机私密区。旧配置按会话编号、原始标题、显示名称保留更严格的限制，标题大小写或空格变化不能绕过限制。通过普通收件箱导入且未排除的历史消息按 Raw Memory 当前规则可供已连接的本机 Agent 使用。使用「导入普通文字（仅本机）」入口时，导入内容会锁定在本设备。旧版整会话授权接口已停用。所有者逐条授予本机读取权限不会开放同会话其他消息，也不会扩大远程授权或移动导出范围。

助手只采样当前聚焦的单个前台窗口。暂停、离开、切换窗口、无法核实标题、锁屏和长间断会切断连续片段。发现同名歧义时跳过，关联导入历史须显式合并。聊天标题本身无法证明联系人身份。助手不保证收录两次采样之间就消失的文字，也无法区分同一天分屏出现的完全相同、同一侧、没有其他识别信息的气泡。若输入区主题或布局无法辨认，可能发生漏收或误收，应先用虚构文字校准。

## 插件安装方法（推荐 3 选 1）

打开 **Raw Memory** 客户端 → 左侧栏点 **`连接器`** → 切到 **`安装插件（使用方法）`**：

1. **方式 A：订阅社区目录一键安装**
   在「社区插件目录」粘贴目录地址订阅并点击安装：
   ```text
   https://raw.githubusercontent.com/BENZEMA216/rawmemory-connectors-registry/main/registry.json
   ```
2. **方式 B：粘贴 Release `.rmplugin` 直链安装**
   在已发布版本的 Assets 中复制对应 .rmplugin 直链，核对社区目录 SHA-256。
3. **方式 C：下载 `.rmplugin` 本地拖拽上传**
   从本仓库 [Releases](https://github.com/BENZEMA216/rawmemory-connector-wechat/releases) 下载已发布的 .rmplugin 拖入上传区。

安装完成后，从左侧栏「社区连接器」进入「设置」，按需点击「启动进程」。

## 通知恢复与验证

1. 先在连接器设置中确认已启用「系统通知流实时捕获」，并选择需要收录的会话。全通知开关默认关闭。请勿为排障扩大收录范围。
2. 确认 macOS 允许微信显示通知横幅，并检查专注模式和预览设置。此插件仅能处理系统实际显示、内容可识别且符合范围的消息。隐藏正文时不会恢复内容。
3. 在[系统设置的辅助功能权限](https://support.apple.com/guide/mac-help/allow-accessibility-apps-to-access-your-mac-mh43185/mac)中核对实际请求者。由 Raw Memory 启动助手时和独立运行时，macOS 显示的授权对象可能不同。仅向你确认过的应用或助手授权。OCR 的录屏权限不能替代通知横幅的辅助功能权限。诊断时以当前运行助手的状态为准，避免用另一个启动环境的权限代替。
4. 助手每 30 秒重新检查权限和订阅，休眠或锁屏时停用，恢复后重新订阅。若 macOS 要求重启，按系统提示重新打开相应应用。授权恢复后可用一条新发的、可见的合成测试横幅验证。实时订阅只处理新横幅。开启本机通知补采后，还会核对系统近七天仍保留、正文可见的普通文字。
5. 排障可查看插件状态目录的 `daemon_health.json`。该文件只含健康信息。核对心跳时间，确认当前进程仍在运行。`notif_state` 反映订阅状态，`notif_subscription_count` 记录本轮注册成功的事件类型数。`notif_unavailable_since_ms` 是当前进程首次连续观察到故障的 Unix 毫秒数，暂停、停用或恢复后为 0。它无法确定哪条通知实际漏收。

| 通知状态 | 判断 |
| --- | --- |
| `starting` / `paused` | 正在启动、暂停、休眠或锁屏 |
| `disabled` / `no_scope` | 开关关闭或配置不可用，或当前未选任何通知范围 |
| `accessibility_denied` | 运行助手缺少辅助功能授权 |
| `center_unavailable` / `registration_failed` | 未找到通知中心进程，或事件订阅失败。助手会自动重试 |
| `attached` | 至少有一类事件订阅成功。请结合 `last_notif_at_ms` 核对最近实际新增记录。OCR 成功或仅订阅成功不会推进此时间 |

### 如何判断采集在哪一步停止

`daemon_health.json` 的计数从本次助手进程启动开始。先确认心跳、权限和订阅状态，再核对下列变化。

- `ocr_attempts` 与 `last_ocr_attempt_ms` 记录进入识别流程的次数及最近时间。相同画面、未找到候选、读取错误分别记入 `ocr_unchanged`、`ocr_no_candidates`、`ocr_read_errors`。取消或策略变化可能使一次尝试提前结束。
- `ocr_no_window` 记录前台检查时没有可读窗口的次数。`ocr_no_header` 和 `ocr_no_body` 分列未找到标题、找到标题但没有可入库消息的次数，两者已包括在 `ocr_no_candidates` 里。
- `ocr_header_text_rejected` 统计标题区出现了文字或未能识别的图案，但无法确认标题的次数，已包括在 `ocr_no_header` 里。计数不含标题原文或截图。
- `ocr_self_candidates` 统计本人的消息候选。`ocr_group_peer_candidates` 统计群里其他成员的消息候选，其中未认出昵称的计入 `ocr_group_sender_unknown`。同一条消息可能多次出现在画面中，这些计数均在去重前产生。`ocr_duplicate`、`notif_duplicate` 记录投递前过滤的重复候选。
- `ocr_title_held` 记录暂存帧数，`ocr_title_recovered_candidates` 记录群名恢复后补回的候选数，`ocr_sender_tracked_candidates` 记录沿用此前归属的候选数。只有服务确认更新记录才计入 `ocr_sender_updates`，不会重复计入新增消息。
- `notif_` 和 `ocr_` 分别统计通知与识别。每批结束重试后，`candidates` 记入候选条数，`created` 只记服务确认的新增条数。无法确认结果的候选进入 `unconfirmed`。成功去重可能使新增为零。
- 计数不包含联系人、正文或窗口名。助手没有设备全部消息的独立清单，不能据此计算历史漏采率。旧任务超时后返回时不会中断接替它的新任务。

## 本地从源码构建与重新打包

```bash
# 默认使用 ad-hoc 签名，构建时校验签名并检查本机路径残留
CODESIGN_IDENTITY="-" ./scripts/build_plugin.sh

# 仅本机调试如需沿用开发证书，显式指定本机已有的签名身份
CODESIGN_IDENTITY="$LOCAL_SIGNING_IDENTITY" ./scripts/build_plugin.sh
```

构建完成后将在 `dist/` 产出：
- `rawmemory-connector-wechat-v0.4.13.rmplugin`（本地构建产物，发布前需校验）
- `registry-entry.json`（含 SHA-256，可直接提交 PR 到社区目录仓库的 `registry.json`）

## 验证

在 macOS 14+、Xcode 和已准备好的 Raw Memory 开发环境中，使用该环境的 Python 运行 `swift/WeChatConnectorHelper/Tests/verify.py`。验证器编译排除主程序的独立 Swift 探针，给 Apple Vision 输入内存合成图，数据只发送到随机端口的本机测试服务。验证器模拟通知权限拒绝、恢复和撤回，检查同一条横幅只入库一次。它还注入 503、重定向和不完整回执，检查重试、重复画面、滚动、同文消息、历史重导、逐条授权与撤回、私密证据写入 Markdown 的拦截，以及远程与移动镜像的隔离。测试服务以临时目录启动 Workbench，无需屏幕、辅助功能或真实账号。

同一环境下运行 `swift/WeChatConnectorHelper/Tests/verify_continuity.py` 可验证合成群聊在标题丢失、切群、昵称迟到、服务中断、插件重启、删除和索引重建后的实际入库结果。

实机验收另行记录 macOS 与客户端版本、起止时间、采样间隔和每个采样时刻可见的测试标记。仅在用户指定的唯一标题纯测试会话进行。关闭通知和其他采集面，逐次验证前台、换会话、最小化、锁屏、恢复、滚动与重播。统计预期、实际、重复、漏收，以及侧栏、草稿和其他会话的意外命中数。确认恢复后的新消息属于新片段。重复导入同一份选定的脱敏历史，核对第二次新增为零。校准报告只保留计数，不留截图和姓名。

---

## 生态边界说明 / Independent Ecosystem Links

| 仓库 | 边界定位 | 说明 |
| :--- | :---: | :--- |
| **[BENZEMA216/rawmemory-connector-wechat](https://github.com/BENZEMA216/rawmemory-connector-wechat)** | 非官方独立社区插件 | 独立进程通过本地 `:8765` 总线推送，与 Raw Memory 核心物理隔离 *（当前仓库）* |
| **[BENZEMA216/rawmemory-connectors-registry](https://github.com/BENZEMA216/rawmemory-connectors-registry)** | 独立社区目录 | 社区插件 `registry.json` 一键订阅目录 |
| **[rawmemory/raw-memory](https://github.com/rawmemory/raw-memory)** | 官方核心 | Raw Memory 本地记忆引擎与 `Raw Memory.app`（不含任何第三方 IM 代码） |
