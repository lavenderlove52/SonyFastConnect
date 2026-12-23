#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers

enum ExportBorderStyle: String, CaseIterable, Identifiable, Sendable {
    case none = "无边框"
    case filmWhite = "经典白框"
    case polaroidBottom = "拍立得底栏"
    case cinemaBlack = "电影黑框"

    var id: String { rawValue }
}

struct ExportWatermarkConfig: Equatable, Sendable {
    var borderStyle: ExportBorderStyle = .none
    var customText: String = ""
    var showCameraModel: Bool = true
    var showEXIF: Bool = true
    var showDate: Bool = true

    var isActive: Bool {
        borderStyle != .none || !customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static let styleKey = "sfc.export.watermark.borderStyle"
    private static let textKey = "sfc.export.watermark.customText"
    private static let modelKey = "sfc.export.watermark.showModel"
    private static let exifKey = "sfc.export.watermark.showEXIF"
    private static let dateKey = "sfc.export.watermark.showDate"

    static func load() -> ExportWatermarkConfig {
        let d = UserDefaults.standard
        let style = ExportBorderStyle(rawValue: d.string(forKey: styleKey) ?? "") ?? .none
        return ExportWatermarkConfig(
            borderStyle: style,
            customText: d.string(forKey: textKey) ?? "",
            showCameraModel: d.object(forKey: modelKey) as? Bool ?? true,
            showEXIF: d.object(forKey: exifKey) as? Bool ?? true,
            showDate: d.object(forKey: dateKey) as? Bool ?? true
        )
    }

    func save() {
        let d = UserDefaults.standard
        d.set(borderStyle.rawValue, forKey: Self.styleKey)
        d.set(customText, forKey: Self.textKey)
        d.set(showCameraModel, forKey: Self.modelKey)
        d.set(showEXIF, forKey: Self.exifKey)
        d.set(showDate, forKey: Self.dateKey)
    }
}

/// Renders editorial borders (white film frame, Polaroid bottom bar, cinema black)
/// and custom watermark / camera model / EXIF / date typography onto exported JPEGs.
enum ExportWatermarkRenderer {
    static func applyToJPEG(
        _ jpegData: Data,
        config: ExportWatermarkConfig,
        cameraModel: String,
        exifSummary: String
    ) -> Data {
        guard config.isActive,
              let src = UIImage(data: jpegData),
              let cgImage = src.cgImage else {
            return jpegData
        }

        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let shortSide = min(w, h)

        let sidePad: CGFloat
        let topPad: CGFloat
        let bottomPad: CGFloat
        let bgColor: UIColor
        let titleColor: UIColor
        let subColor: UIColor

        switch config.borderStyle {
        case .none:
            sidePad = 0; topPad = 0; bottomPad = 0
            bgColor = .clear
            titleColor = UIColor.white.withAlphaComponent(0.92)
            subColor = UIColor.white.withAlphaComponent(0.78)
        case .filmWhite:
            let pad = max(24, (shortSide * 0.042).rounded())
            sidePad = pad; topPad = pad; bottomPad = (pad * 1.45).rounded()
            bgColor = UIColor(red: 0.98, green: 0.98, blue: 0.97, alpha: 1)
            titleColor = UIColor(white: 0.11, alpha: 1)
            subColor = UIColor(white: 0.45, alpha: 1)
        case .polaroidBottom:
            let pad = max(24, (shortSide * 0.038).rounded())
            sidePad = pad; topPad = pad; bottomPad = max(120, (shortSide * 0.14).rounded())
            bgColor = UIColor(red: 0.99, green: 0.99, blue: 0.98, alpha: 1)
            titleColor = UIColor(white: 0.09, alpha: 1)
            subColor = UIColor(white: 0.43, alpha: 1)
        case .cinemaBlack:
            let pad = max(24, (shortSide * 0.04).rounded())
            sidePad = pad; topPad = pad; bottomPad = max(100, (shortSide * 0.115).rounded())
            bgColor = UIColor(red: 0.055, green: 0.055, blue: 0.065, alpha: 1)
            titleColor = UIColor(white: 0.95, alpha: 1)
            subColor = UIColor(white: 0.65, alpha: 1)
        }

        let outSize = CGSize(width: w + sidePad * 2, height: h + topPad + bottomPad)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = (config.borderStyle != .none)
        format.preferredRange = .extended

        let renderer = UIGraphicsImageRenderer(size: outSize, format: format)
        let rendered = renderer.image { ctx in
            if config.borderStyle != .none {
                bgColor.setFill()
                ctx.fill(CGRect(origin: .zero, size: outSize))
            }
            src.draw(in: CGRect(x: sidePad, y: topPad, width: w, height: h))

            let trimmedCustom = config.customText.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedModel = cameraModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedExif = exifSummary.trimmingCharacters(in: .whitespacesAndNewlines)

            let leftTitle: String
            if !trimmedCustom.isEmpty {
                leftTitle = trimmedCustom
            } else if config.showCameraModel && !trimmedModel.isEmpty {
                leftTitle = "Shot on \(trimmedModel)"
            } else {
                leftTitle = ""
            }

            var rightParts: [String] = []
            if !trimmedCustom.isEmpty && config.showCameraModel && !trimmedModel.isEmpty {
                rightParts.append(trimmedModel)
            }
            if config.showEXIF && !trimmedExif.isEmpty {
                rightParts.append(trimmedExif)
            }
            if config.showDate {
                let df = DateFormatter()
                df.dateFormat = "yyyy.MM.dd"
                rightParts.append(df.string(from: Date()))
            }
            let rightSubtitle = rightParts.joined(separator: "  •  ")

            guard !leftTitle.isEmpty || !rightSubtitle.isEmpty else { return }

            let titleFont = UIFont.systemFont(ofSize: max(22, shortSide * 0.028), weight: .semibold)
            let subFont = UIFont.monospacedSystemFont(ofSize: max(17, shortSide * 0.020), weight: .regular)

            let shadow = NSShadow()
            if config.borderStyle == .none {
                shadow.shadowColor = UIColor.black.withAlphaComponent(0.68)
                shadow.shadowOffset = CGSize(width: 0, height: 2)
                shadow.shadowBlurRadius = 5
            }

            var titleAttrs: [NSAttributedString.Key: Any] = [
                .font: titleFont,
                .foregroundColor: titleColor
            ]
            var subAttrs: [NSAttributedString.Key: Any] = [
                .font: subFont,
                .foregroundColor: subColor
            ]
            if config.borderStyle == .none {
                titleAttrs[.shadow] = shadow
                subAttrs[.shadow] = shadow
            }

            if config.borderStyle == .none {
                let margin = max(28, shortSide * 0.032)
                let combined = [leftTitle, rightSubtitle].filter { !$0.isEmpty }.joined(separator: "  |  ")
                let ns = combined as NSString
                let sz = ns.size(withAttributes: titleAttrs)
                ns.draw(
                    at: CGPoint(x: outSize.width - margin - sz.width, y: outSize.height - margin - sz.height),
                    withAttributes: titleAttrs
                )
            } else {
                let padX = max(sidePad, shortSide * 0.045)
                let barMidY = topPad + h + bottomPad * 0.52
                if !leftTitle.isEmpty {
                    let ns = leftTitle as NSString
                    let sz = ns.size(withAttributes: titleAttrs)
                    ns.draw(at: CGPoint(x: padX, y: barMidY - sz.height * 0.5), withAttributes: titleAttrs)
                }
                if !rightSubtitle.isEmpty {
                    let ns = rightSubtitle as NSString
                    let sz = ns.size(withAttributes: subAttrs)
                    ns.draw(
                        at: CGPoint(x: outSize.width - padX - sz.width, y: barMidY - sz.height * 0.5),
                        withAttributes: subAttrs
                    )
                }
            }
        }

        // Preserve original EXIF metadata from `jpegData` when re-encoding.
        guard let outCG = rendered.cgImage else { return jpegData }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return rendered.jpegData(compressionQuality: 0.95) ?? jpegData
        }
        var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.95]
        if let srcSource = CGImageSourceCreateWithData(jpegData as CFData, nil),
           let srcProps = CGImageSourceCopyPropertiesAtIndex(srcSource, 0, nil) as? [CFString: Any] {
            if let exif = srcProps[kCGImagePropertyExifDictionary] {
                props[kCGImagePropertyExifDictionary] = exif
            }
            if let tiff = srcProps[kCGImagePropertyTIFFDictionary] {
                props[kCGImagePropertyTIFFDictionary] = tiff
            }
            if let gps = srcProps[kCGImagePropertyGPSDictionary] {
                props[kCGImagePropertyGPSDictionary] = gps
            }
        }
        CGImageDestinationAddImage(dest, outCG, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return rendered.jpegData(compressionQuality: 0.95) ?? jpegData
        }
        return outData as Data
    }
}

struct ExportWatermarkSettingsSheet: View {
    @Binding var config: ExportWatermarkConfig
    let onDismiss: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("边框样式") {
                    Picker("样式", selection: $config.borderStyle) {
                        ForEach(ExportBorderStyle.allCases) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("自定义水印文字") {
                    TextField("自定义签名（留空则显示相机型号）", text: $config.customText)
                }

                Section("附加信息") {
                    Toggle("显示相机型号", isOn: $config.showCameraModel)
                    Toggle("显示 EXIF 拍摄参数", isOn: $config.showEXIF)
                    Toggle("显示日期", isOn: $config.showDate)
                }
            }
            .navigationTitle("导出边框与水印")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        config.save()
                        onDismiss()
                    }
                }
            }
        }
    }
}
#endif
