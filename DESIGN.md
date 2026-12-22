# SonyFastConnect Design System (`DESIGN.md`)

> Adapted from the **Impeccable** design craft philosophy (`distill`, `quieter`, `typeset`, `adapt`, `clarify`, `critique`, `polish`) for **Apple HIG Pro Photography** (inspired by iOS 18 Photos, Halide, Lightroom iPad, and Final Cut Camera).
> Minimum target: **iOS 16.2 / iPadOS 16.2**.

---

## 1. Visual Identity & Surface Rules

SonyFastConnect has **two intentional visual worlds** — never mix them carelessly:

1. **System Adaptive Surfaces** (`相机首页`, `相机相册`, `P图工作室`, `设置`)
   - Background: `Color(uiColor: .systemGroupedBackground)`
   - Card surface: `Color(uiColor: .secondarySystemGroupedBackground)` with `0.5pt` `AppleTheme.hairline` stroke
   - Primary CTA: High-contrast monochrome capsule (`ApplePrimaryPillStyle`: `.primary` fill, `.systemBackground` label)
   - Secondary CTA: Subtle tinted capsule (`AppleSecondaryPillStyle`: `Color.primary.opacity(0.065)`)
   - **Rule**: No rainbow gradients, no stacked identical full-width cards when a 2-column workbench grid is cleaner, no raw `.bordered` / `.borderedProminent` buttons.

2. **Pro Dark-Room Studios** (`遥控拍摄`, `14-bit RAW 调色`, `PS 自由画布`, `Live 实况图`, `全屏看图`)
   - Canvas void: pure `#000000` (or `Color(white: 0.11)` PS pasteboard for Canvas Studio so out-of-bounds layers are legible)
   - Control deck / Inspector: `AppleTheme.studioDeck` (`Color(white: 0.08)`) bounded strictly by `.safeAreaInset` (never overlaps Dynamic Island or Home Indicator)
   - Chips & controls: `AppleTheme.studioChip` (`Color.white.opacity(0.10)`)
   - **Single Accent Color**: `AppleTheme.cameraGold` (`#FFD60A`) reserved strictly for *active values, modified indicators, focus boxes, and locked/highlighted states*. Functional status exceptions: `.green` (connected / AF locked), `.red` (REC / destructive delete / AF failed).

---

## 2. Typography & Hierarchy (`typeset`)

- Use `.monospacedDigit()` on **every** numeric readout (shutter speed, aperture, ISO, EV, pixel dimensions, countdowns, FPS, percentages) so numbers never jitter when scrubbing.
- Prefer **clear 3-tier hierarchy**: Headline (`.headline` / `.subheadline.weight(.semibold)`), Control Label (`.caption.weight(.semibold)`), Metadata (`.caption2` / `10pt monospaced`).
- **Touch targets**: Interactive handles and icon controls must provide ≥ `44×44pt` hit areas via `.contentShape(Rectangle())` even when visually compact.

---

## 3. Anti-AI-Slop Guardrails (`distill` & `quieter`)

- **No HUD overcrowding**: Never place more than 4 pills in a single top viewfinder row on iPhone; separate live status badges (`REC`, `取消追踪`) from utility toggles (`放大`, `人眼锁`, `辅助`).
- **No accidental gesture traps**: On scrollable canvases (`1000×10000` PS Canvas), unselected/locked layers must never hijack vertical `ScrollView` pan gestures.
- **No card-inside-card nesting** or redundant explanatory paragraphs where a 1-line label suffices.

---

## 4. Multi-Device Adaptation (`adapt` — iPhone + iPadOS 16.2)

- **Compact width (`iPhone`)**: Classic vertical thumb-reachable bottom dock (`safeAreaInset(edge: .bottom)`).
- **Regular width (`iPadOS 16.2+`)**: True side-by-side pro workstation layouts (`HStack` with expansive left canvas/monitor + `300–340pt` right inspector panel) for:
  - `RemoteControlView` (Left live monitor + Right exposure & shutter deck)
  - `RAWColorEditorView` (Left photo canvas + Right Lightroom inspector)
  - `CanvasStudioView` (Left PS pasteboard + Right layer/size/alignment inspector)

---

## 5. Microcopy Guidelines (`clarify`)

- Speak **photographer language**, never raw protocol jargon:
  - Avoid exposing hex opcodes (`0x9207`, `0xD21D`, `PTP/IP`) in user-facing alerts or dialogs.
  - Explain *what happened* and *what to tap next* in plain Chinese (≤ 2 short lines).

---

## 6. iOS / iPadOS 16.2 Compatibility Rules

- No `@Observable` (use `ObservableObject` + `@Published`).
- No 2-parameter `.onChange(of:) { _, new in }` (use 1-parameter `{ new in }`).
- No `MagnifyGesture` / `RotateGesture` (use `MagnificationGesture` / `RotationGesture`).
- No `ContentUnavailableView` or `.coordinateSpace(.named(...))` (use `VStack` / `.coordinateSpace(name: ...)`).
- Guard `.presentationBackground(...)` behind `if #available(iOS 16.4, *)` via `.darkPresentationBackground()`.
