# rawmemory-connector-wechat

> **社区免责声明**：本仓库是独立社区维护的非官方 [Raw Memory](https://github.com/rawmemory/context-instrumentality-project) 连接器插件，与腾讯 / 微信及 Raw Memory 主项目无任何官方关联。本插件严格仅使用 macOS 官方 `ScreenCaptureKit`、`Apple Vision` 与 `Accessibility` 接口在内存中处理用户当前可见内容，**绝不破解本地加密数据库、绝不注入微信进程、绝不落盘任何截图**。

## 为什么独立分仓？
为了与 Raw Memory 主引擎实现彻底的风险与职责隔离：
- **Raw Memory 主程序**不包含任何微信代码、Bundle ID 或商标；
- 本连接器作为独立进程运行，通过本地标准开放总线 `POST http://127.0.0.1:8765/api/v2/events/batch` 向 Raw Memory 推送结构化事件；
- 用户按需从独立社区仓库自愿下载、独立授权、随时一键卸载。

## 支持能力
- **私聊 / 群聊**：Apple Vision 内存级 OCR + 绿气泡发送方识别 + 系统通知横幅流 + 会话永久合并
- **朋友圈 (`Moments`)**：独立动态切块与去重，严格默认 `local_only`（仅本机私密）
- **公众号文章 / 微信内置浏览器 (`WeChatAppEx`)**：向下滚动自动去重拼合完整长文
- **收藏 / 订阅号消息** + 可选 **视频号文案 / 微信小程序**
- **离线导出导入**：支持粘贴合并转发、WeFlow / Arkme / JSONL / CSV / TXT / ZIP

## 插件安装方法（推荐 3 选 1）

打开 **Raw Memory** 客户端 → 左侧栏点 **`连接器`** → 切到 **`安装插件（使用方法）`**：

1. **方式 A：订阅社区目录一键安装**
   在「社区插件目录」粘贴目录地址订阅并点击安装：
   ```text
   https://raw.githubusercontent.com/BENZEMA216/rawmemory-connectors-registry/main/registry.json
   ```
2. **方式 B：粘贴 Release `.rmplugin` 直链安装**
   ```text
   https://github.com/BENZEMA216/rawmemory-connector-wechat/releases/download/v0.4.0/rawmemory-connector-wechat-v0.4.0.rmplugin
   ```
3. **方式 C：下载 `.rmplugin` 本地拖拽上传**
   从本仓库 [Releases](https://github.com/BENZEMA216/rawmemory-connector-wechat/releases) 下载 `rawmemory-connector-wechat-v0.4.0.rmplugin` 拖入上传区。

安装完成后，左侧栏「社区连接器」自动出现入口；点右上角 **`设置` → `启动进程`** 并按提示在 macOS 系统设置里仅向独立插件二进制（`~/.local/share/context-hub-v2/plugins/rawmemory-connector-wechat/bin/wechat-connector-helper`）授予「录屏」或「辅助功能」权限。

## 本地从源码构建与重新打包

```bash
# 公开发布包推荐使用 ad-hoc 签名（不绑定个人开发者证书）
CODESIGN_IDENTITY="-" ./scripts/build_plugin.sh

# 本机自用如需跨重建保留 macOS 权限，可省略 CODESIGN_IDENTITY 自动使用本地开发证书
./scripts/build_plugin.sh
```

构建完成后将在 `dist/` 产出：
- `rawmemory-connector-wechat-v0.4.0.rmplugin`（可直接上传至 GitHub Release）
- `registry-entry.json`（含 SHA-256，可直接提交 PR 到社区目录仓库的 `registry.json`）
