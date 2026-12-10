# 相册大图页 EXIF 显示方案（草案）

> 文档状态：Draft v0.1（待真机验证）  
> 更新日期：2026-12-10  
> 适用范围：相册 Tab 的全屏大图页（`SwipePhotoViewer`）

## 1. 背景与现状

- 相册大图页当前只显示文件名、序号/总数、文件大小（`PhotoGalleryView.swift` 顶栏），没有快门、ISO、光圈、焦距。
- `CameraMediaItem` 只含名称、大小、拍摄时间、路径等，不含曝光参数。
- P图调色页已能显示 EXIF：RAW 来自 LibRaw；JPEG/HEIF 已通过 ImageIO 读取（本次实现）。
- 相机列表接口（PTP 内容接口 / Scalar getContentList）目前未解析逐张照片的曝光参数。

## 2. 未知问题（需真机验证）

| 编号 | 问题 | 影响 |
|---|---|---|
| G1 | 相机 screennail（约 1616×1080）是否保留完整 EXIF | 决定列表/大图能否不下载原图就显示参数 |
| G2 | 原图下载得到的 JPEG/HEIF 是否含完整 EXIF | 决定「下载后显示」方案 |
| G3 | PTP/Scalar 内容列表是否提供曝光参数或额外的 object property 接口 | 决定能否在列表阶段就有参数 |
| G4 | ARW 原图（A7M5）是否可读取曝光参数（LibRaw 已支持） | 决定 RAW 的显示路径 |

## 3. 候选方案

### 3.1 方案 A：下载/预览数据后本地解析（推荐，风险最低）

- 在大图页首次加载预览或原图后：
  - JPEG/HEIF：`CGImageSourceCopyPropertiesAtIndex` 读 `Exif` 字典（与调色页同一实现）。
  - ARW：`LibRaw` 解码结果中的 `shutter_sec / aperture / iso / focal_length_mm`（已有）。
- 优点：不依赖相机额外接口；缺点：预览图若被裁剪则无 EXIF，只能等原图。

### 3.2 方案 B：相机侧补充 object property（需验证 G3）

- 如果内容接口能返回捕获属性，在 `listContents` 阶段填充 `CameraMediaItem` 扩展字段。
- 优点：列表即可显示；缺点：需协议证据，未知工作量大。

### 3.3 方案 C：只显示拍摄时间与文件名（降级）

- 明确不做曝光参数，避免误导。

## 4. 推荐路线

1. **先实现方案 A 的 JPEG/HEIF 部分**（复用调色页实现，仅当大图页已持有原图字节时生效）。
2. 真机验证 G1：若 screennail 带 EXIF，可把解析提前到预览加载阶段。
3. 若 G1 不成立且用户需要列表即显示，再评估方案 B（先做只读探针）。

## 5. UI 设计要点

- 大图页顶栏或底部信息条增加一行：`1/250s · f/2.8 · ISO 400 · 50mm`，缺失字段自动省略。
- 无数据时显示「EXIF 暂不可用（需先下载原图）」，不显示伪造值。
- 横屏/小屏时信息行可折叠，避免遮挡画面。
- 点击可展开完整 EXIF（相机、镜头、拍摄时间、文件大小）。

## 6. 分步实施

### Step 1：大图页 JPEG/HEIF EXIF 显示

- 目的：已下载或已预览的原图显示曝光参数。
- 涉及：`PhotoGalleryView.swift`、`RAWColorGradingEngine` 中可复用的解析逻辑（可抽成共享工具）。
- 验收：JPEG/HEIF 大图页显示正确的快门/ISO/光圈/焦距；无 EXIF 时不显示错误值。

### Step 2：真机验证 G1/G2/G4

- 记录 screennail 与原始文件是否带 EXIF，ARW 参数是否准确。
- 证据写入 `docs/A7M5_PROTOCOL_EVIDENCE_MATRIX.md`。

### Step 3（可选）：列表级参数（方案 B）

- 仅在 Step 2 证实有接口时进行。

## 7. 验收标准

- 有 EXIF 的文件显示参数，无 EXIF 的文件明确提示。
- 显示值与相机回放界面一致（同机型同固件抽查）。
- 不因解析失败影响预览、下载与导入。
