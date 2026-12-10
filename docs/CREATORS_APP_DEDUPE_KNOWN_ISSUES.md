# Creators' App 相册兼容与导入去重：遗留问题与验证清单

> 状态：Draft，代码改动已完成并通过代码评审修复，等待 Xcode 构建与真机验证
> 最后更新：2026-12-10
> 范围：iOS App 导入相机照片/视频时，识别系统照片库中已存在的文件（含 Sony Creators' App 导入的），避免重复导入，并将新文件写入本 App 自有相册

## 1. 背景

需求：兼容 Creators' App 的目录。如果其中已存在导入过的照片和视频，不再导入；如果不存在的，写入本软件自己的位置，不往 Creators' App 的目录写文件。

iOS 上的实际形态：

- App 之间不能直接读写彼此的沙盒目录，Creators' App 保存到手机的照片会进入系统「照片」库，通常落在它自己创建的相册中。
- 因此「Creators' App 的目录」在实现上等价于：系统照片库里由 Creators' App 导入的资产（按相册名探测）。
- 本 App 只读取这些资产用于判断是否已存在，新文件通过 PhotoKit 写入本 App 新建的 `SonyFastConnect` 相册；不对 Creators' App 相册做任何写入或修改。

已确认的产品选择：

| 决策点 | 选择 |
|---|---|
| Creators' App 的存放方式 | 有独立相册，自动探测 |
| 「已存在」匹配条件 | 文件名 + 拍摄时间（±2 秒） |
| 新文件落点 | 新建 `SonyFastConnect` 相册 |

## 2. 方案要点

1. **权限**：优先申请 `.readWrite`（读照片库 + 建相册）；被拒时退回 `.addOnly`，此时只能写入系统「最近项目」，无法核对相册已有文件，只能用本地索引去重。
2. **相册探测**：枚举系统普通相册，标题含 `creators` / `imaging edge`（不区分大小写）的视为 Creators 系相册，并排除本 App 的 `SonyFastConnect` 相册；找到时只扫描这些相册 + 本 App 相册，找不到时扫描整个照片库兜底。原先过宽的 `sony` 关键字已移除，避免用户自建 "Sony 2024" 之类相册把扫描范围收窄。
3. **索引**：按 `PHAssetResource.originalFilename` 的最后一段、小写化后建索引，记录 `creationDate`、是否为视频。
4. **匹配**：文件名相同 + 媒体类型（照片/视频）相同 + 拍摄时间差 ≤ 2 秒。相机拍摄时间缺失时**不再**判定为已存在，宁可重新导入也不漏导。
5. **保存**：`PHAssetCreationRequest` 创建资产（通过 `PHAssetResourceCreationOptions.originalFilename` 保留相机文件名），并在同一个 change block 中加入 `SonyFastConnect` 相册；相册不存在时自动创建。
6. **界面联动**：相册列表拉取后（仅在已有读权限、不弹窗时）重建内存索引。相册命中只作为当前会话的 `libraryIndex`，不写入持久导入索引；「仅显示未导入」和「一键导入 N 张新照片」同时参考本地导入索引与相册索引。

## 3. 已落地改动（4 步）

| 文件 | 改动 | 状态 |
|---|---|---|
| `ios/SonyFastConnect/Sources/SonyFastConnectApp/PhotoLibraryImporter.swift` | 新增文件。`PhotoLibraryIndex`（相册扫描、文件名+拍摄时间匹配，无拍摄时间不跳过）；`PhotoLibraryImporter`（权限申请与回退、索引构建、`SonyFastConnect` 相册创建、保存时设置 `originalFilename` 并加入相册） | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyFastConnectApp/TransferManager.swift` | 批量导入先建照片库索引，命中「相册已存在」即跳过并计入新计数；保存改走 `PhotoLibraryImporter.save`；完成横幅区分「跳过已导入」「跳过相册已存在」；无读权限时追加说明；保存成功后先写导入索引再检查取消 | 已改，未编译 |
| `ios/SonyFastConnect/Sources/SonyFastConnectApp/PhotoGalleryView.swift` | 列表加载后只重建内存相册索引；新增 `isAlreadyImported`（本地索引 + 相册索引）统一筛选/计数/角标；单张保存先查本地索引、再查相册索引，命中即跳过；「再存」显式跳过相册去重；保存改走本 App 相册 | 已改，未编译 |
| `ios/SonyFastConnectiOS/Info.plist` | `NSPhotoLibraryUsageDescription` 文案补充「检查已导入文件、避免重复保存」 | 已改，未编译 |

补充说明：

- App target 通过本地 SPM 包 `SonyFastConnectApp` 编译源码，新增的 `PhotoLibraryImporter.swift` 自动纳入编译，无需修改 `project.pbxproj`。
- `retryFailed` 不会重建照片库索引，只重试此前失败的项。

### 3.1 代码评审后的修复（2026-12-10）

| 编号 | 修复 | 位置 |
|---|---|---|
| R1 | 无拍摄时间不再仅凭文件名判为已存在，避免换卡/格式化后重名文件漏导 | `PhotoLibraryImporter.swift` `contains` |
| R2 | 保存时设置 `PHAssetResourceCreationOptions.originalFilename`，本 App 自己的导入可被文件名索引识别 | `PhotoLibraryImporter.swift` `save` |
| R3 | 相册命中只保存在内存 `libraryIndex`，不再写入持久导入索引，避免"相册里存在"被误当成"本 App 已导入" | `PhotoGalleryView.swift` `refreshLibraryIndex` |
| R4 | 「仅未导入」、一键导入计数、全选未导入、缩略图角标统一使用 `isAlreadyImported`（本地索引 + 相册索引） | `PhotoGalleryView.swift` |
| R5 | 「再存」显式跳过相册去重，已从 Photos 删除的文件可以重新保存 | `PhotoGalleryView.swift` `downloadAndSaveOriginal` |
| R6 | 断点键加入文件大小与拍摄时间，陈旧断点不会被拼接到同名新文件 | `TransferManager.swift` `partialURL` |
| R7 | 取消时复位在途条目；保存成功后先写导入索引再检查取消，避免重复导入 | `TransferManager.swift` `cancel` / `executeQueue` |

R6/R7 属于断点续传范围；模式判定相关修复见 `SEND_TO_SMARTPHONE_KNOWN_ISSUES.md`。

## 4. 遗留问题清单

| 编号 | 严重度 | 问题 | 影响 | 待办 | 状态 |
|---|---|---|---|---|---|
| C1 | P0 | Windows 环境没有 Swift/Xcode 工具链，本轮改动全部未编译 | 可能存在编译错误、并发隔离警告或 PhotoKit API 用法问题 | 在 macOS / Xcode 完成构建，修正编译问题 | 未解决 |
| C2 | P0 | 匹配依赖 `PHAsset.creationDate`，假定 Creators' App 导入的资产保留了原始拍摄时间 | 若 Creators' App 或 Photos 把日期改成导入时间，文件名相同但时间对不上，会重复导入 | 真机核对；失效时改为「来自 Creators 系相册的文件名命中即视为已存在」，或增加 `PHAssetResourceManager` 逐字节比对候选 | 未解决 |
| C3 | P1 | 相机拍摄时间为空时曾退化为仅文件名匹配 | 换卡/格式化后相机重名（如 `DSC00001`）可能被误判为已存在而跳过，造成漏导 | 已改为无拍摄时间不判定已存在；真机确认换卡重名场景（R1） | 已修复 |
| C4 | P1 | 相册探测依赖标题关键字 `creators` / `imaging edge`（已移除过宽的 `sony`） | 若 Creators' App 相册名被本地化或改名，探测不到会退回全库扫描 | 真机确认实际相册名；必要时补充关键字或增加用户手动选择相册 | 部分修复 |
| C5 | P1 | 全库兜底扫描逐资产调用 `PHAssetResource.assetResources(for:)` | 几万张照片的库首次扫描明显变慢，且发生在列表刷新/批量导入开始时 | 真机测量；过慢时改为分页、后台增量建索引或只扫指定相册 | 未解决 |
| C6 | P1 | 用户只授予 `.addOnly` 时无法读库 | 无法识别 Creators' App 已导入项，只能按本地索引去重；新文件进「最近项目」而非本 App 相册 | UI 已有完成横幅提示；考虑在导入前明确引导用户改授权 | 未解决 |
| C7 | P1 | `.limited`（受限相册权限）下只能看到用户授权的照片 | Creators' App 相册可能不可见，去重失效 | 真机验证受限授权场景；必要时提示「选择更多照片」 | 未解决 |
| C8 | P2 | `startBatch` 的空间预检仍按本地索引计算，相册已存在的文件被计入所需空间；已完成的断点也只按剩余字节计入 | 手机空间临界时可能误报空间不足，或反之预检通过后逐个失败 | 将预检移到索引构建之后，并按实际需要写入的字节计算 | 未解决 |
| C9 | P2 | 相册列表只在刷新时重建索引，导入新项后内存 `libraryIndex` 不含它们 | 依赖本地索引兜底，功能不缺失，但索引不是实时状态 | 批量完成后按需刷新索引 | 未解决 |
| C10 | P2 | 手动多选「批量导入」也会跳过照片库已存在项（`skipAlreadyImported: false` 只针对本地索引） | 用户无法通过多选强制重复导入同一文件 | 确认是否符合预期；若需要强制导入，增加显式「重新导入」入口 | 未解决 |
| C11 | P2 | 未处理 RAW+JPEG 配对、Live Photo 等复合资产的去重语义 | 扩展名不同，通常互不影响；Live Photo 不作为相机导入格式 | 真机确认 RAW+JPEG 同拍场景 | 未解决 |
| C12 | P2 | 工作区原有未提交改动（`TransferManager.swift` 等）与本次改动可能混在同一 diff | 提交评审时难以区分断点续传改动与本次去重改动 | 提交前按功能拆分 diff / commit | 未解决 |
| C13 | P3 | 新增逻辑没有自动化测试，现有测试 target 只覆盖 `SonyProtocolCore` | 匹配规则回归只能靠真机 | 将匹配规则抽成不依赖 PhotoKit 的纯函数后可加单测 | 未解决 |

## 5. 真机验证清单

### 5.1 权限与基础导入

- [ ] 首次导入弹出「照片」读写权限；允许后能正常导入。
- [ ] 拒绝读权限、仅允许添加时：仍能导入，完成横幅显示「无相册读取权限，仅按本地记录去重」。
- [ ] 从 iOS 设置改为「受限访问」后，验证导入与去重行为。

### 5.2 Creators' App 去重

- [ ] 在 Creators' App 中导入若干张相机照片/视频。
- [ ] 回到本 App 拉取相机列表：这些文件应显示为已导入，「仅显示未导入」不再列出它们。
- [ ] 点「一键导入 N 张新照片」：不应重新下载已存在项，横幅出现「跳过相册已存在 X 张」。
- [ ] 对已存在项执行单张保存：提示「相册中已存在，已跳过」，不发起下载。
- [ ] 在 Photos 中删除已导入的照片后，全屏页点「再存」应能重新下载并保存（R5）。
- [ ] 手动多选包含已存在项后批量导入：已存在项应被跳过（C10）。

### 5.3 新文件落点

- [ ] 导入的新照片/视频出现在系统「照片」的 `SonyFastConnect` 相册中。
- [ ] Creators' App 相册内容、数量、排序未被本 App 修改。
- [ ] 本 App 重复导入同一批后，`SonyFastConnect` 相册无重复项。

### 5.4 匹配边界

- [ ] 换卡或格式化相机卡后，拍摄同名的不同文件不会被误跳过（C3 / R1）。
- [ ] 无拍摄时间的条目（如「发送到智能手机」模式）不会因相册中存在同名文件而被跳过（R1）。
- [ ] 检查 Creators' App 导入资产在 Photos 中的拍摄时间是否与相机列表的拍摄时间一致（C2）。
- [ ] 视频文件（MP4/MOV）同样能识别与跳过。
- [ ] HEIF/RAW（ARW）文件按预期识别与跳过。
- [ ] 若相册名不含探测关键字，确认全库兜底扫描能找到已存在项（C4）。

### 5.5 证据留存

每次测试记录：相机型号与固件、Creators' App 版本、iPhone / iOS 版本、相册实际名称、导入前后的文件数量、跳过计数、失败时的完整提示文案与 Xcode 日志（`[SonyFastConnect]` 前缀）。

## 6. 相关文件

- `ios/SonyFastConnect/Sources/SonyFastConnectApp/PhotoLibraryImporter.swift`（新增）
- `ios/SonyFastConnect/Sources/SonyFastConnectApp/TransferManager.swift`
- `ios/SonyFastConnect/Sources/SonyFastConnectApp/PhotoGalleryView.swift`
- `ios/SonyFastConnectiOS/Info.plist`
- `REQUIREMENTS_AND_DESIGN.md`（FR-009 增量同步、FR-017 导入后管理、8.6 分组与相册）

## 7. 变更记录

| 日期 | 内容 |
|---|---|
| 2026-12-10 | 初稿：记录四步改动、13 项遗留问题与真机验证清单 |
| 2026-12-10 | 代码评审后更新：记录 R1–R7 修复、C3 已修复、C4 部分修复、补充再存与无拍摄时间去重验证项 |
