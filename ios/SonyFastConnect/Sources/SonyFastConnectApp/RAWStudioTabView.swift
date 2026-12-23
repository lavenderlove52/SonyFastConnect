#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Photos
import PhotosUI
import UniformTypeIdentifiers
import CoreLocation

/// Dedicated 4th bottom tab ("P图"):
/// Lets users pick ARW / JPEG photos directly from the iPhone Photos library (including ARW originals
/// previously saved by this app!), open from Files app (SSD / iCloud), or resume recently cached ARWs.
struct RAWStudioTabView: View {
    var isCameraConnected: Bool = false
    var onDisconnectCamera: (() -> Void)? = nil
    @ObservedObject var batchManager: BatchTransferManager
    var onEnterHeavyEditor: () -> Void = {}

    @State private var selectedPickerItem: PhotosPickerItem?
    @State private var activeEditorSource: RAWEditorSource?
    @State private var showCanvasStudio: Bool = false
    @State private var showSingleLivePhotoStudio: Bool = false
    @State private var showLivePhotoStudio: Bool = false
    @State private var showLUTManager: Bool = false
    @State private var showShootingTips: Bool = false
    @State private var showFilesImporter: Bool = false
    @ObservedObject private var lutStore = LUTLibraryStore.shared
    @State private var isExtractingPhoto: Bool = false
    @State private var statusBanner: String?
    @State private var cachedFiles: [URL] = []

    @AppStorage("sfc.photos.writeGPS") private var writePhoneGPS: Bool = true
    @StateObject private var locationProvider = PhoneLocationProvider()

    private static var rawCacheDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("sfc-raw-cache", isDirectory: true)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if batchManager.isRunning {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("后台正在传输相机原图（\(batchManager.completedCount)/\(batchManager.queue.count)）")
                                    .font(.caption.weight(.semibold))
                                if !batchManager.currentFileName.isEmpty {
                                    Text(batchManager.currentFileName)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer()
                        }
                        .padding(12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    heroCard
                    creativeToolsGrid
                    lutLibraryRow

                    if let status = statusBanner {
                        HStack(spacing: 8) {
                            if isExtractingPhoto {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "info.circle.fill").foregroundStyle(.blue)
                            }
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        .padding(12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    recentCachedSection
                }
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("P图工作室")
            .toolbar {
                if isCameraConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            onDisconnectCamera?()
                            statusBanner = "已断开相机连接，机身可正常休眠省电"
                        } label: {
                            Label("断开相机", systemImage: "wifi.slash")
                                .font(.caption.weight(.semibold))
                        }
                        .tint(.orange)
                    }
                }
            }
            .onAppear {
                refreshCachedFiles()
                lutStore.reload()
                if writePhoneGPS { locationProvider.startUpdating() }
            }
            .onDisappear {
                locationProvider.stopUpdating()
            }
            .onChange(of: selectedPickerItem) { newItem in
                guard let newItem else { return }
                Task {
                    await openFromPhotosPicker(newItem)
                    selectedPickerItem = nil
                }
            }
            .fullScreenCover(item: $activeEditorSource, onDismiss: {
                refreshCachedFiles()
            }) { src in
                RAWColorEditorView(
                    source: src,
                    gpsLocation: writePhoneGPS ? locationProvider.latestLocation : nil,
                    onClose: { activeEditorSource = nil }
                )
                .onAppear { onEnterHeavyEditor() }
                .darkPresentationBackground()
                .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $showCanvasStudio) {
                CanvasStudioView(onClose: { showCanvasStudio = false })
                    .onAppear { onEnterHeavyEditor() }
                    .darkPresentationBackground()
                    .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $showSingleLivePhotoStudio, onDismiss: {
                lutStore.reload()
            }) {
                LivePhotoStudioView(
                    initialMode: .single,
                    lockLayoutMode: true,
                    onClose: { showSingleLivePhotoStudio = false }
                )
                .onAppear { onEnterHeavyEditor() }
                .darkPresentationBackground()
                .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $showLivePhotoStudio, onDismiss: {
                lutStore.reload()
            }) {
                LivePhotoStudioView(
                    initialMode: .threePanelVertical,
                    lockLayoutMode: false,
                    onClose: { showLivePhotoStudio = false }
                )
                .onAppear { onEnterHeavyEditor() }
                .darkPresentationBackground()
                .preferredColorScheme(.dark)
            }
            .sheet(isPresented: $showLUTManager, onDismiss: {
                lutStore.reload()
            }) {
                LUTLibraryManagerSheet(lutStore: lutStore)
            }
            .sheet(isPresented: $showShootingTips) {
                SceneShootingTipsSheet(onDismiss: { showShootingTips = false })
                    .preferredColorScheme(.dark)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showShootingTips = true
                    } label: {
                        Label("参数速查", systemImage: "lightbulb.fill")
                    }
                }
            }
            .fileImporter(
                isPresented: $showFilesImporter,
                allowedContentTypes: [
                    UTType(filenameExtension: "arw") ?? .rawImage,
                    .rawImage,
                    .jpeg,
                    .heic,
                    .image
                ],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    activeEditorSource = .localFile(url)
                }
            }
        }
        .overlay {
            if isExtractingPhoto {
                extractionLoadingOverlay
            }
        }
    }

    // Keeps the frame black from PhotosPicker dismissal until the dark editor cover takes over.
    private var extractionLoadingOverlay: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                Text(statusBanner ?? "正在读取原始文件...")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.85))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
        }
    }

    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 48, height: 48)
                    Image(systemName: "slider.horizontal.3")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.primary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("14-bit ARW 暗房")
                        .font(.headline)
                    Text("原生解 A7M5 / α6400 ARW · 手动降噪 · 3D LUT")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(spacing: 10) {
                PhotosPicker(
                    selection: $selectedPickerItem,
                    matching: .images,
                    preferredItemEncoding: .current,
                    photoLibrary: .shared()
                ) {
                    Label("从手机相册选择 ARW / 照片", systemImage: "photo.on.rectangle")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(Color.primary)
                        .clipShape(Capsule())
                }
                .disabled(isExtractingPhoto)

                Button {
                    showFilesImporter = true
                } label: {
                    Label("从「文件」打开（外接盘 / iCloud）", systemImage: "folder")
                }
                .buttonStyle(AppleSecondaryPillStyle())
                .disabled(isExtractingPhoto)
            }
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(AppleTheme.hairline, lineWidth: 0.5)
        )
    }

    /// Distilled 2-column studio grid (eliminates repetitive full-width card stacking).
    private var creativeToolsGrid: some View {
        HStack(spacing: 12) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showCanvasStudio = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 40, height: 40)
                        Image(systemName: "rectangle.on.rectangle.angled")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("PS 自由画布")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("长图排版 · 磁吸对齐")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(AppleTheme.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showSingleLivePhotoStudio = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 40, height: 40)
                        Image(systemName: "livephoto")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("单视频 Live 图")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("剪切 · 选封面 · LUT")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(AppleTheme.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showLivePhotoStudio = true
            } label: {
                VStack(alignment: .leading, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                            .frame(width: 40, height: 40)
                        Image(systemName: "rectangle.split.1x2")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("三格 Live 图")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("三横屏合竖屏实况")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(AppleTheme.hairline, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)
        }
    }

    /// Compact single-row LUT library entry (no unnecessary card bloat).
    private var lutLibraryRow: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showLUTManager = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 36, height: 36)
                    Image(systemName: "cube.transparent")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("本机 .cube LUT 库")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(lutStore.savedLUTs.isEmpty
                         ? "导入 3D LUT，调色与实况图共用"
                         : "已保存 \(lutStore.savedLUTs.count) 个 LUT · 支持导出到 SD 卡")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(AppleTheme.hairline, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var recentCachedSection: some View {
        if !cachedFiles.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("最近打开 / 已缓存原图")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Button("清空缓存") {
                        clearCache()
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                VStack(spacing: 0) {
                    ForEach(Array(cachedFiles.enumerated()), id: \.element) { idx, fileURL in
                        Button {
                            activeEditorSource = .localFile(fileURL)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: fileURL.pathExtension.lowercased() == "arw" ? "camera.filters" : "photo")
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(fileURL.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(fileSizeLabel(for: fileURL))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(fileURL.pathExtension.uppercased())
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.primary.opacity(0.06))
                                    .clipShape(Capsule())
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                        if idx < cachedFiles.count - 1 {
                            Divider().padding(.leading, 56)
                        }
                    }
                }
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
    }

    // MARK: - Extract 14-bit Original ARW from iPhone Photos Library

    @MainActor
    private func openFromPhotosPicker(_ item: PhotosPickerItem) async {
        isExtractingPhoto = true
        statusBanner = "正在从相册读取原始文件..."
        defer { isExtractingPhoto = false }

        do {
            try FileManager.default.createDirectory(at: Self.rawCacheDirectory, withIntermediateDirectories: true)

            // 1. Best path: fetch exact PHAsset & extract untouched 14-bit .ARW resource off the main queue
            // (running PHAssetResource.assetResources on the main queue triggers PhotoKit on-demand XPC stalls).
            if let assetID = item.itemIdentifier {
                let authStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                if authStatus == .authorized || authStatus == .limited {
                    let cacheDir = Self.rawCacheDirectory
                    if let destURL = try await Self.extractAssetResourceOffMain(assetID: assetID, cacheDir: cacheDir) {
                        statusBanner = nil
                        refreshCachedFiles()
                        activeEditorSource = .localFile(destURL)
                        return
                    }
                }
            }

            // 2. Fallback: load transferable raw bytes directly from PhotosPickerItem
            if let data = try await item.loadTransferable(type: Data.self) {
                let ext = detectExtension(from: data, supportedTypes: item.supportedContentTypes)
                let fileName = "IMG_\(Int(Date().timeIntervalSince1970)).\(ext)"
                let destURL = Self.rawCacheDirectory.appendingPathComponent(fileName)
                try data.write(to: destURL, options: .atomic)
                statusBanner = nil
                refreshCachedFiles()
                activeEditorSource = .localFile(destURL)
                return
            }

            statusBanner = "未能从相册读取该照片，请确认已允许访问「照片」"
        } catch {
            statusBanner = "读取相册失败：\(error.localizedDescription)"
        }
    }

    private nonisolated static func extractAssetResourceOffMain(assetID: String, cacheDir: URL) async throws -> URL? {
        try await Task.detached(priority: .userInitiated) {
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
            guard let asset = fetched.firstObject else { return nil }
            let resources = PHAssetResource.assetResources(for: asset)
            // Prefer .arw / RAW resource over rendered JPEG if both exist (RAW+JPEG pair or ARW original)
            let targetRes = resources.first { res in
                let ext = (res.originalFilename as NSString).pathExtension.lowercased()
                return ext == "arw" || ext == "dng" || ext == "raw" || res.type == .alternatePhoto
            } ?? resources.first { $0.type == .photo } ?? resources.first

            guard let targetRes else { return nil }
            let rawName = targetRes.originalFilename.isEmpty ? "photo.arw" : targetRes.originalFilename
            let idPrefix = String(assetID.prefix(8)).replacingOccurrences(of: "/", with: "_")
            let destURL = cacheDir.appendingPathComponent("\(idPrefix)_\(rawName)")
            if FileManager.default.fileExists(atPath: destURL.path) {
                try FileManager.default.removeItem(at: destURL)
            }
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: targetRes, toFile: destURL, options: options) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            return destURL
        }.value
    }

    private func detectExtension(from data: Data, supportedTypes: [UTType]) -> String {
        if supportedTypes.contains(where: { $0.preferredFilenameExtension?.lowercased() == "arw" }) {
            return "arw"
        }
        // TIFF header ("II*\0" or "MM\0*") is used by Sony ARW / DNG RAW files
        if data.count >= 4 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            let b2 = data[data.startIndex + 2]
            if (b0 == 0x49 && b1 == 0x49 && b2 == 0x2A) || (b0 == 0x4D && b1 == 0x4D) {
                return "arw"
            }
        }
        return "jpg"
    }

    private func refreshCachedFiles() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: Self.rawCacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            cachedFiles = []
            return
        }
        cachedFiles = urls.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    private func clearCache() {
        try? FileManager.default.removeItem(at: Self.rawCacheDirectory)
        cachedFiles = []
        statusBanner = "已清空临时原图缓存"
    }

    private func fileSizeLabel(for url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let mb = Double(bytes) / (1024 * 1024)
        return String(format: "%.1f MB", mb)
    }
}

/// Phone-side `.cube` 3D LUT manager (CAMERA_LUT_MANAGEMENT_PLAN Step 1):
/// Import, validate, rename, delete, and export `.cube` files to Files/SD card.
private struct LUTLibraryManagerSheet: View {
    @ObservedObject var lutStore: LUTLibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var showImporter: Bool = false
    @State private var renamingItem: StoredLUTItem?
    @State private var renameText: String = ""
    @State private var deletingItem: StoredLUTItem?
    @State private var feedbackMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if let msg = feedbackMessage {
                    Section {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    if lutStore.savedLUTs.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "cube.transparent")
                                .font(.system(size: 32))
                                .foregroundStyle(.secondary)
                            Text("暂无保存的 LUT")
                                .font(.headline)
                            Text("点击右上角「导入」添加任意标准 3D .cube 文件，ARW 暗房与 Live 实况图均可直接选用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(lutStore.savedLUTs) { item in
                            HStack(spacing: 12) {
                                Image(systemName: "cube.transparent")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                    Text(lutMetaLabel(for: item.fileURL))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                ShareLink(item: item.fileURL) {
                                    Image(systemName: "square.and.arrow.up")
                                        .font(.body)
                                }
                                .buttonStyle(.borderless)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    deletingItem = item
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    renamingItem = item
                                    renameText = item.name
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button {
                                    renamingItem = item
                                    renameText = item.name
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                ShareLink(item: item.fileURL) {
                                    Label("导出到「文件」/ SD 卡", systemImage: "square.and.arrow.up")
                                }
                                Divider()
                                Button(role: .destructive) {
                                    deletingItem = item
                                } label: {
                                    Label("删除 LUT", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    Text("已保存（\(lutStore.savedLUTs.count)）")
                }

                Section("导入到索尼相机（SD 卡中转指引）") {
                    Text("点击任意 LUT 右侧分享图标 → 存储到「文件」或读卡器 SD 卡的 `/PRIVATE/SONY/PRO/LUT/` 目录，再在相机「曝光/颜色 → 颜色/色调 → 管理用户 LUT」中导入即可。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("本机 LUT 库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("导入", systemImage: "plus")
                    }
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [UTType(filenameExtension: "cube"), .plainText, .data].compactMap { $0 },
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    do {
                        let stored = try lutStore.importLUT(from: url)
                        feedbackMessage = "已导入并校验通过：\(stored.name)"
                    } catch {
                        feedbackMessage = "导入失败：\(error.localizedDescription)"
                    }
                case .failure(let err):
                    feedbackMessage = "选择文件失败：\(err.localizedDescription)"
                }
            }
            .alert("重命名 LUT", isPresented: Binding(
                get: { renamingItem != nil },
                set: { if !$0 { renamingItem = nil } }
            )) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renamingItem = nil }
                Button("确定") {
                    if let target = renamingItem {
                        do {
                            let updated = try lutStore.rename(target, to: renameText)
                            feedbackMessage = "已重命名为：\(updated.name)"
                        } catch {
                            feedbackMessage = error.localizedDescription
                        }
                    }
                    renamingItem = nil
                }
            }
            .confirmationDialog(
                "删除 LUT？",
                isPresented: Binding(
                    get: { deletingItem != nil },
                    set: { if !$0 { deletingItem = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("删除 \(deletingItem?.name ?? "")", role: .destructive) {
                    if let target = deletingItem {
                        lutStore.delete(target)
                        feedbackMessage = "已删除：\(target.name)"
                    }
                    deletingItem = nil
                }
                Button("取消", role: .cancel) { deletingItem = nil }
            } message: {
                Text("删除后不可恢复，但不影响已导出的成片。")
            }
        }
    }

    private func lutMetaLabel(for url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let kb = max(1, bytes / 1024)
        return "\(kb) KB • .cube"
    }
}
#endif
