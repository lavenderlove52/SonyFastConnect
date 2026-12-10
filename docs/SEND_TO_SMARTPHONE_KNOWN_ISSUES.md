# 「发送到智能手机」模式支持：遗留问题与验证清单

> 状态：Draft，模式判定已按代码评审修复，等待 Xcode 构建与真机验证
> 最后更新：2026-12-10
> 范围：iOS App 对相机「发送到智能手机」（传输模式）与「遥控拍摄 / 使用智能手机控制」（遥控模式）的区分支持

## 1. 背景

本次改动为连接层补充了"相机当前处于哪种功能模式"的语义，并在 UI 上区分：

- **遥控模式**：支持遥控、实时取景与传输。
- **传输模式（发送到智能手机）**：仅支持浏览与下载，遥控相关入口被禁用。

当前阻塞：**手头无法连接相机**，以下所有真机行为均未验证。本文档记录已落地改动、当前连接问题的排查项和全部遗留问题，待相机可用后按第 5 节逐项验证。

## 2. 已落地改动（3 步）

| 文件 | 改动 | 状态 |
|---|---|---|
| `ios/SonyFastConnect/Sources/SonyProtocolCore/CameraConnectionConfig.swift` | 新增 `CameraAccessMode`（`.remoteControl` / `.transferOnly` / `.unknown`）；`CameraDeviceSummary` 增加 `accessMode` 字段，默认 `.unknown` | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyProtocolCore/SonyScalarWebAPIClient.swift` | 连接时按 API 列表判定模式：包含远程拍摄 API → 遥控；仅有 avContent / UPnP ContentDirectory → 传输；列图切到 `Contents Transfer` 后自动恢复 `Remote Shooting` | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyProtocolCore/PTPIPSession.swift` | A7M5 / 直连 PTP/IP 连接成功暂固定返回 `.remoteControl` | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyFastConnectApp/ContentView.swift` | 连接成功状态显示模式；设备卡片模式徽标；传输模式下遥控快捷入口置灰；未发现/失败提示覆盖两种相机模式；首次连接引导补充模式区别 | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyFastConnectApp/RemoteControlView.swift` | 新增 `accessMode` 入参；传输模式下禁用全部控制、不自动开取景、显示切换提示卡片 | 已改，未编译 |

判定规则摘要：

- α6400 / ScalarWebAPI：`getAvailableApiList` 包含远程拍摄 API（`actTakePicture` / `actHalfPressShutter` / `startLiveview` / `startRecMode`）→ `.remoteControl`；取不到 API 列表时退回 endpoint 判断；仅有 avContent / UPnP ContentDirectory → `.transferOnly`。
- A7M5 / PTP/IP：连接成功即 `.remoteControl`（未区分功能模式）。
- 模式未知时 UI 不显示徽标，行为与改动前一致。

### 2.1 代码评审后的修复（2026-12-10）

| 编号 | 修复 | 位置 |
|---|---|---|
| M1 | `accessMode` 判定不再只看 endpoint，要求 API 列表包含远程拍摄方法；取不到列表才退回旧逻辑 | `SonyScalarWebAPIClient.connect` |
| M2 | 回退探活不再把 JSON-RPC 错误响应（如 "Not Available Now"）当作 camera 服务存在 | `SonyScalarWebAPIClient.probeCameraJSONRPC` |
| M3 | 列图切到 `Contents Transfer` 后，遥控模式连接会在结束（含异常路径）时恢复 `Remote Shooting` 并刷新 API 列表 | `SonyScalarWebAPIClient.listContentsViaAVContent` |

## 3. 当前阻塞：无法连接相机

### 3.1 现象

- 用户反馈当前无法连接相机，未提供错误文案、状态栏文字或日志。

### 3.2 与本次改动的关系

本次改动**没有触碰 TCP 探测、SSH 握手、PTP/IP 会话建立或 ScalarWebAPI 端点发现路径**，仅在连接成功后增加 `accessMode` 字段和 UI 展示，理论上不会直接导致"连不上"。但不能排除以下情况：

- App 因编译错误未能更新，实际运行的仍是旧包；
- 相机端模式 / Wi-Fi 状态变化；
- IP 变化或本地网络权限被重置。

### 3.3 排查清单（按优先级）

1. **构建**：Xcode 是否构建通过？若失败，先按编译错误处理，再谈连接。
2. **相机端**：是否开机、屏幕未休眠，已开启「遥控拍摄」（A7M5）/「使用智能手机控制」（α6400）或「发送到智能手机」。
3. **网络**：iPhone 是否已连到相机 SSID（Wi-Fi Direct `DIRECT-...`）或相机已接入 iPhone 热点 / 同一路由器。
4. **权限**：iOS「设置 → 隐私与安全性 → 本地网络」是否允许本 App。
5. **IP**：Wi-Fi Direct 固定 `192.168.122.1`；iPhone 热点 `172.20.10.2–14`；路由器网段由 DHCP 分配。确认 App 内"上次相机 IP"是否仍有效。
6. **A7M5 凭据**：SSH 22 是否可达；「访问验证信息」用户名/密码是否变更。
7. **α6400 服务**：端口 `64321`（UPnP）、`8080` / `10000`（ScalarWebAPI）是否开放。

### 3.4 需要补充的信息

复现时请记录：App 状态栏文字、错误提示卡片内容、Xcode 控制台日志（`[SonyFastConnect]` 前缀）、相机型号与当前功能模式、iPhone 当前 Wi-Fi、目标 IP。

## 4. 遗留问题清单

| 编号 | 严重度 | 问题 | 影响 | 待办 |
|---|---|---|---|---|
| L1 | P0 | A7M5「发送到智能手机」模式未验证，PTP/IP 路径固定判为遥控模式 | 若该模式不启动 SSH/PTP/IP，则表现为"无法连接"；若启动但拒绝遥控，App 会误判为遥控模式，不显示传输提示，操作时才报错 | 真机确认该模式下的端口与凭据；必要时增加连接后能力探测 |
| L2 | P0 | α6400 模式判定已从"是否发现 camera 服务"改为"API 列表是否包含远程拍摄方法"（M1/M2），但真机行为未确认 | 传输模式若仍返回带远程 API 的列表会误判为遥控；遥控模式若 API 列表获取失败且无 content 端点会误判 | 分别在两种相机菜单下抓取 `dd.xml`、`getAvailableApiList` 返回与端口状态 |
| L3 | P1 | UPnP ContentDirectory 的列表 / 下载 fallback 仅在代码层面存在 | 传输模式下列表或下载可能为空 / 失败，尚未实机验证 | 在 α6400 传输模式下验证相册列表、缩略图与原图下载 |
| L4 | P1 | 相机「在相机上选择」子模式只暴露已勾选照片 | App 未识别该子模式，用户可能误以为照片丢失 | 文档提示；或连接后提示"仅显示相机上已选择的照片" |
| L5 | P1 | 传输模式下 App 回到前台仍会调用 `fetchProperties()`（`ContentView` 场景生命周期逻辑） | 预期失败但被静默吞掉，可能产生无意义日志或状态抖动 | 传输模式下跳过属性刷新 |
| L6 | P2 | `RemoteControlView` 仅禁用控制区，底部"遥控"Tab 仍可见 | 可接受，但入口仍存在 | 视体验决定是否隐藏 Tab 或改图标 |
| L7 | P1 | Windows 环境无 Swift/Xcode 工具链，无法编译与运行 iOS 单测 | 所有改动未经编译验证 | 在 macOS / Xcode 完成构建与测试 |
| L8 | P2 | 工作区原有未提交的断点续传改动（`TransferManager.swift`、`AutoSonyCameraClient.swift`、`CameraConnectionConfig.swift`、`PTPIPSession.swift`）与本次改动混在一起 | 提交评审时难以区分两类改动 | 提交前按功能拆分 diff / commit |
| L9 | P2 | A7M5 在热点 / 路由器拓扑下的传输模式 IP 与凭据未验证 | 热点连接下的模式判定与可达性未知 | 在 iPhone 热点下分别验证遥控与传输模式 |
| L10 | P2 | `SonyScalarWebAPIClient.isSessionAlive()` 仅返回 `connected` 标志 | 传输会话断开后 UI 可能延迟发现 | 视需要增加真实探活 |
| L11 | P1 | 列图后恢复 `Remote Shooting` 的时序与真机效果未验证（M3） | 若相机不接受恢复指令或耗时较长，从相册返回遥控页后快门/取景仍可能短时失败 | 真机验证：打开相册 → 返回遥控 → 快门/取景；必要时在遥控页进入时重试恢复 |

## 5. 真机验证清单（相机可用后）

### 5.1 α6400 / Imaging Edge Mobile 世代

- [ ] 「使用智能手机控制」模式连接：模式徽标应为「遥控模式」（绿），遥控页可开取景、快门、AF。
- [ ] 「发送到智能手机」模式连接：模式徽标应为「传输模式」（橙），相册可列出照片、预览、下载原图。
- [ ] 传输模式下打开「遥控」Tab：不应自动开取景，控制区禁用，显示切换提示。
- [ ] 传输模式下「遥控与实时取景」快捷入口置灰。
- [ ] 遥控模式连接后打开「相册」再返回「遥控」，快门/取景仍可用（M3 / L11）。
- [ ] 记录两种模式下的 `dd.xml` 内容、`getAvailableApiList` 返回与开放端口，确认 L2。

### 5.2 A7M5 / Creators' App 世代

- [ ] 「遥控拍摄」模式连接：模式徽标「遥控模式」，遥控与传输均可用。
- [ ] 「发送到智能手机」模式连接：记录 SSH 22 / PTP 15740 是否可达、连接是否成功、判定结果（L1）。
- [ ] iPhone 热点拓扑下重复以上两项（L9）。

### 5.3 证据留存

每次测试记录：相机型号与固件、相机功能模式、网络拓扑与 IP、App 状态栏文字、模式徽标、失败时的完整错误文案与 Xcode 日志。

## 6. 相关文件

- `ios/SonyFastConnect/Sources/SonyProtocolCore/CameraConnectionConfig.swift`
- `ios/SonyFastConnect/Sources/SonyProtocolCore/SonyScalarWebAPIClient.swift`
- `ios/SonyFastConnect/Sources/SonyProtocolCore/PTPIPSession.swift`
- `ios/SonyFastConnect/Sources/SonyFastConnectApp/ContentView.swift`
- `ios/SonyFastConnect/Sources/SonyFastConnectApp/RemoteControlView.swift`
- `ios/SonyFastConnect/README.md`（A7M5 协议前提）

## 7. 变更记录

| 日期 | 内容 |
|---|---|
| 2026-12-10 | 初稿：记录三步改动、当前连接阻塞、10 项遗留问题与真机验证清单 |
| 2026-12-10 | 代码评审后更新：记录 M1–M3 模式判定修复、更新 L2、新增 L11 与相册返回遥控验证项 |
