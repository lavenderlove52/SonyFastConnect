#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit

/// Built-in curated Chinese & English typography presets (zero external font bundle bloat).
enum PhotoTextFontStyle: String, CaseIterable, Identifiable, Sendable {
    case pingFang   = "苹方黑体"
    case songti     = "宋体优雅"
    case kaiti      = "楷体手写"
    case rounded    = "圆体可爱"
    case poster     = "粗体海报"
    case typewriter = "打字机"
    case magazine   = "杂志衬线"
    case script     = "手写英文"

    var id: String { rawValue }

    func uiFont(size: CGFloat) -> UIFont {
        switch self {
        case .pingFang:
            return UIFont(name: "PingFangSC-Semibold", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: .semibold)
        case .songti:
            return UIFont(name: "STSongti-SC-Regular", size: size)
                ?? UIFont(name: "SongtiSC-Regular", size: size)
                ?? UIFont(name: "HiraMinProN-W3", size: size)
                ?? UIFont(name: "Georgia", size: size)
                ?? UIFont.systemFont(ofSize: size)
        case .kaiti:
            return UIFont(name: "STKaitiSC-Regular", size: size)
                ?? UIFont(name: "KaitiSC-Regular", size: size)
                ?? UIFont.italicSystemFont(ofSize: size)
        case .rounded:
            if let desc = UIFont.systemFont(ofSize: size, weight: .semibold).fontDescriptor.withDesign(.rounded) {
                return UIFont(descriptor: desc, size: size)
            }
            return UIFont.systemFont(ofSize: size, weight: .semibold)
        case .poster:
            return UIFont(name: "PingFangSC-Heavy", size: size)
                ?? UIFont.systemFont(ofSize: size, weight: .heavy)
        case .typewriter:
            if let desc = UIFont.systemFont(ofSize: size, weight: .medium).fontDescriptor.withDesign(.monospaced) {
                return UIFont(descriptor: desc, size: size)
            }
            return UIFont.monospacedSystemFont(ofSize: size, weight: .medium)
        case .magazine:
            return UIFont(name: "Georgia-Bold", size: size)
                ?? UIFont(name: "Baskerville-SemiBold", size: size)
                ?? UIFont.boldSystemFont(ofSize: size)
        case .script:
            return UIFont(name: "SnellRoundhand-Bold", size: size)
                ?? UIFont(name: "BradleyHandITCTT-Bold", size: size)
                ?? UIFont.italicSystemFont(ofSize: size)
        }
    }

    func swiftUIFont(size: CGFloat) -> Font {
        Font(uiFont(size: size))
    }
}

enum PhotoOverlayDirection: String, CaseIterable, Identifiable, Sendable {
    case horizontal = "横排"
    case vertical   = "竖排"

    var id: String { rawValue }
}

enum PhotoOverlayKind: String, Sendable, Equatable {
    case text
    case emoji
}

/// Curated editorial color swatches for photo typography.
enum PhotoTextSwatch: String, CaseIterable, Identifiable, Sendable {
    case white      = "#FFFFFF"
    case black      = "#111111"
    case cameraGold = "#FFD60A"
    case filmRed    = "#FF453A"
    case cream      = "#F5E6C8"
    case skyBlue    = "#38A3FF"
    case forest     = "#34C759"
    case blush      = "#F4B6C2"

    var id: String { rawValue }

    var uiColor: UIColor {
        switch self {
        case .white:      return .white
        case .black:      return UIColor(white: 0.08, alpha: 1)
        case .cameraGold: return UIColor(red: 1.0, green: 0.84, blue: 0.04, alpha: 1)
        case .filmRed:    return UIColor(red: 1.0, green: 0.27, blue: 0.23, alpha: 1)
        case .cream:      return UIColor(red: 0.96, green: 0.90, blue: 0.78, alpha: 1)
        case .skyBlue:    return UIColor(red: 0.22, green: 0.64, blue: 1.0, alpha: 1)
        case .forest:     return UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)
        case .blush:      return UIColor(red: 0.96, green: 0.71, blue: 0.76, alpha: 1)
        }
    }

    var color: Color { Color(uiColor: uiColor) }
}

/// A single text or Apple Emoji sticker positioned in normalized photo coordinates (`0...1`).
struct PhotoOverlayItem: Identifiable, Equatable, Sendable {
    let id: UUID
    var kind: PhotoOverlayKind
    var content: String
    /// Normalized center `(0...1, 0...1)` relative to the photo's fitted bounds.
    var normalizedPosition: CGPoint
    /// Scale multiplier relative to the base font size (`0.4 ... 3.5`).
    var scale: CGFloat
    /// Rotation angle in degrees (`-180 ... 180`).
    var rotationDegrees: Double
    var fontStyle: PhotoTextFontStyle
    var direction: PhotoOverlayDirection
    var swatch: PhotoTextSwatch
    var hasBackground: Bool
    var opacity: Double

    init(
        id: UUID = UUID(),
        kind: PhotoOverlayKind,
        content: String,
        normalizedPosition: CGPoint = CGPoint(x: 0.5, y: 0.5),
        scale: CGFloat = 1.0,
        rotationDegrees: Double = 0.0,
        fontStyle: PhotoTextFontStyle = .pingFang,
        direction: PhotoOverlayDirection = .horizontal,
        swatch: PhotoTextSwatch = .white,
        hasBackground: Bool = false,
        opacity: Double = 1.0
    ) {
        self.id = id
        self.kind = kind
        self.content = content
        self.normalizedPosition = normalizedPosition
        self.scale = scale
        self.rotationDegrees = rotationDegrees
        self.fontStyle = fontStyle
        self.direction = direction
        self.swatch = swatch
        self.hasBackground = hasBackground
        self.opacity = opacity
    }

    /// Base font size proportional to the photo's shorter dimension so preview & full-res export match 1:1.
    func resolvedFontSize(for referenceSize: CGSize) -> CGFloat {
        let shortSide = max(min(referenceSize.width, referenceSize.height), 1)
        let baseRatio: CGFloat = (kind == .emoji) ? 0.14 : 0.068
        return shortSide * baseRatio * scale
    }
}

/// Curated Apple Color Emoji categories for instant 1-tap sticker placement.
struct AppleEmojiCategory: Identifiable {
    let id: String
    let title: String
    let emojis: [String]

    static let all: [AppleEmojiCategory] = [
        AppleEmojiCategory(
            id: "faces",
            title: "表情",
            emojis: ["😊", "🥹", "😍", "😎", "🥳", "🤩", "🫶", "✨", "🔥", "💯", "🤍", "❤️", "🖤", "💫", "🎉", "🥂"]
        ),
        AppleEmojiCategory(
            id: "photo",
            title: "摄影",
            emojis: ["📷", "📸", "🎞️", "🎬", "📽️", "🌅", "🌇", "🌃", "🌉", "✈️", "🚆", "🗺️", "📍", "🏕️", "🏖️", "🏔️"]
        ),
        AppleEmojiCategory(
            id: "nature",
            title: "自然",
            emojis: ["☀️", "🌤️", "🌙", "⭐️", "🌈", "☁️", "🌸", "🌺", "🌻", "🍀", "🍁", "🍂", "❄️", "🌊", "🌴", "🐱"]
        ),
        AppleEmojiCategory(
            id: "life",
            title: "生活",
            emojis: ["☕️", "🧋", "🍵", "🍰", "🥐", "🍜", "🍣", "🍷", "🎵", "🎧", "📖", "💐", "🎁", "🧸", "🎀", "💎"]
        )
    ]
}

/// Renders text (horizontal & vertical) and Apple Color Emoji stickers onto full-resolution exported images
/// with exact coordinate parity against the SwiftUI preview.
enum PhotoOverlayRenderer {

    /// Composites all overlays directly onto a Display P3 8-bit `CGImage` (4 bytes/px, zero double-JPEG encode/decode).
    static func composite(overlays: [PhotoOverlayItem], ontoCGImage baseCG: CGImage, colorSpace: CGColorSpace) -> CGImage? {
        guard !overlays.isEmpty else { return baseCG }
        let width = baseCG.width
        let height = baseCG.height
        guard width > 0, height > 0 else { return baseCG }

        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let cgCtx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            return baseCG
        }

        // Draw base image upright in standard CG coordinates
        cgCtx.draw(baseCG, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Flip to UIKit top-left coordinate system so NSAttributedString draws upright
        cgCtx.saveGState()
        cgCtx.translateBy(x: 0, y: CGFloat(height))
        cgCtx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(cgCtx)
        let canvasSize = CGSize(width: width, height: height)
        for item in overlays {
            draw(item: item, in: canvasSize, cgContext: cgCtx)
        }
        UIGraphicsPopContext()
        cgCtx.restoreGState()

        return cgCtx.makeImage()
    }

    private static func draw(item: PhotoOverlayItem, in canvasSize: CGSize, cgContext: CGContext) {
        let trimmed = item.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let fontSize = item.resolvedFontSize(for: canvasSize)
        let center = CGPoint(
            x: item.normalizedPosition.x * canvasSize.width,
            y: item.normalizedPosition.y * canvasSize.height
        )

        cgContext.saveGState()
        cgContext.setAlpha(CGFloat(item.opacity))
        cgContext.translateBy(x: center.x, y: center.y)
        cgContext.rotate(by: CGFloat(item.rotationDegrees * .pi / 180.0))

        switch item.kind {
        case .emoji:
            let font = UIFont.systemFont(ofSize: fontSize)
            let attrs: [NSAttributedString.Key: Any] = [.font: font]
            let attrStr = NSAttributedString(string: trimmed, attributes: attrs)
            let textSize = attrStr.size()
            let rect = CGRect(
                x: -textSize.width / 2,
                y: -textSize.height / 2,
                width: textSize.width,
                height: textSize.height
            )
            attrStr.draw(in: rect)

        case .text:
            let font = item.fontStyle.uiFont(size: fontSize)
            let shadow = NSShadow()
            shadow.shadowColor = UIColor.black.withAlphaComponent(item.hasBackground ? 0.15 : 0.55)
            shadow.shadowBlurRadius = max(2, fontSize * 0.14)
            shadow.shadowOffset = CGSize(width: 0, height: max(1, fontSize * 0.04))

            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: item.swatch.uiColor,
                .shadow: shadow
            ]

            let padH = fontSize * 0.42
            let padV = fontSize * 0.28

            if item.direction == .horizontal {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineSpacing = fontSize * 0.18
                var hAttrs = attrs
                hAttrs[.paragraphStyle] = paragraph
                let attrStr = NSAttributedString(string: trimmed, attributes: hAttrs)
                let maxW = canvasSize.width * 0.88
                let bounds = attrStr.boundingRect(
                    with: CGSize(width: maxW, height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading],
                    context: nil
                )
                let textSize = CGSize(width: ceil(bounds.width), height: ceil(bounds.height))

                if item.hasBackground {
                    let bgRect = CGRect(
                        x: -textSize.width / 2 - padH,
                        y: -textSize.height / 2 - padV,
                        width: textSize.width + padH * 2,
                        height: textSize.height + padV * 2
                    )
                    drawPillBackground(in: bgRect, swatch: item.swatch, cornerRadius: fontSize * 0.32, cgContext: cgContext)
                }

                let drawRect = CGRect(
                    x: -textSize.width / 2,
                    y: -textSize.height / 2,
                    width: textSize.width,
                    height: textSize.height
                )
                attrStr.draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            } else {
                // Vertical typography: columns laid out right-to-left (classic CJK editorial style)
                let lines = trimmed.components(separatedBy: .newlines).filter { !$0.isEmpty }
                let columns = lines.isEmpty ? [trimmed] : lines
                let charStepY = fontSize * 1.12
                let colStepX = fontSize * 1.28

                let maxChars = columns.map { $0.count }.max() ?? 1
                let totalW = CGFloat(columns.count) * colStepX
                let totalH = CGFloat(maxChars) * charStepY

                if item.hasBackground {
                    let bgRect = CGRect(
                        x: -totalW / 2 - padV,
                        y: -totalH / 2 - padH * 0.7,
                        width: totalW + padV * 2,
                        height: totalH + padH * 1.4
                    )
                    drawPillBackground(in: bgRect, swatch: item.swatch, cornerRadius: fontSize * 0.32, cgContext: cgContext)
                }

                // Draw columns right-to-left
                for (colIdx, colText) in columns.enumerated() {
                    let reverseIdx = columns.count - 1 - colIdx
                    let colCenterX = -totalW / 2 + (CGFloat(reverseIdx) + 0.5) * colStepX
                    let chars = Array(colText)
                    let colH = CGFloat(chars.count) * charStepY
                    let startY = -colH / 2

                    for (rowIdx, ch) in chars.enumerated() {
                        let s = NSAttributedString(string: String(ch), attributes: attrs)
                        let cSize = s.size()
                        let x = colCenterX - cSize.width / 2
                        let y = startY + CGFloat(rowIdx) * charStepY + (charStepY - cSize.height) / 2
                        s.draw(at: CGPoint(x: x, y: y))
                    }
                }
            }
        }

        cgContext.restoreGState()
    }

    private static func drawPillBackground(in rect: CGRect, swatch: PhotoTextSwatch, cornerRadius: CGFloat, cgContext: CGContext) {
        let bgColor: UIColor = (swatch == .black)
            ? UIColor.white.withAlphaComponent(0.84)
            : UIColor.black.withAlphaComponent(0.58)
        let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
        cgContext.saveGState()
        cgContext.setFillColor(bgColor.cgColor)
        cgContext.addPath(path.cgPath)
        cgContext.fillPath()
        cgContext.restoreGState()
    }
}

/// Live SwiftUI view rendering a single `PhotoOverlayItem` inside the photo's fitted bounds.
struct PhotoOverlayStickerView: View {
    let item: PhotoOverlayItem
    let referenceSize: CGSize
    let isSelected: Bool

    var body: some View {
        let fontSize = item.resolvedFontSize(for: referenceSize)
        let padH = fontSize * 0.42
        let padV = fontSize * 0.28

        Group {
            switch item.kind {
            case .emoji:
                Text(item.content)
                    .font(.system(size: fontSize))
            case .text:
                if item.direction == .horizontal {
                    Text(item.content)
                        .font(item.fontStyle.swiftUIFont(size: fontSize))
                        .foregroundStyle(item.swatch.color)
                        .multilineTextAlignment(.center)
                        .lineSpacing(fontSize * 0.18)
                        .frame(maxWidth: referenceSize.width * 0.88)
                        .shadow(color: .black.opacity(item.hasBackground ? 0.15 : 0.55), radius: max(2, fontSize * 0.14), y: max(1, fontSize * 0.04))
                        .padding(.horizontal, item.hasBackground ? padH : 4)
                        .padding(.vertical, item.hasBackground ? padV : 2)
                        .background {
                            if item.hasBackground {
                                RoundedRectangle(cornerRadius: fontSize * 0.32, style: .continuous)
                                    .fill(item.swatch == .black ? Color.white.opacity(0.84) : Color.black.opacity(0.58))
                            }
                        }
                } else {
                    verticalTextStack(fontSize: fontSize, padH: padH, padV: padV)
                }
            }
        }
        .opacity(item.opacity)
        .padding(isSelected ? 6 : 0)
        .overlay {
            if isSelected {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
            }
        }
        .rotationEffect(.degrees(item.rotationDegrees))
    }

    @ViewBuilder
    private func verticalTextStack(fontSize: CGFloat, padH: CGFloat, padV: CGFloat) -> some View {
        let rawLines = item.content.components(separatedBy: .newlines).filter { !$0.isEmpty }
        let columns = rawLines.isEmpty ? [item.content] : rawLines

        // Display columns right-to-left (classic vertical typography)
        HStack(alignment: .center, spacing: fontSize * 0.28) {
            ForEach(Array(columns.reversed().enumerated()), id: \.offset) { _, col in
                VStack(spacing: fontSize * 0.10) {
                    ForEach(Array(col.enumerated()), id: \.offset) { _, ch in
                        Text(String(ch))
                            .font(item.fontStyle.swiftUIFont(size: fontSize))
                            .foregroundStyle(item.swatch.color)
                            .frame(width: fontSize * 1.05, height: fontSize * 1.02)
                    }
                }
            }
        }
        .shadow(color: .black.opacity(item.hasBackground ? 0.15 : 0.55), radius: max(2, fontSize * 0.14), y: max(1, fontSize * 0.04))
        .padding(.horizontal, item.hasBackground ? padV : 4)
        .padding(.vertical, item.hasBackground ? padH * 0.7 : 4)
        .background {
            if item.hasBackground {
                RoundedRectangle(cornerRadius: fontSize * 0.32, style: .continuous)
                    .fill(item.swatch == .black ? Color.white.opacity(0.84) : Color.black.opacity(0.58))
            }
        }
    }
}
#endif
