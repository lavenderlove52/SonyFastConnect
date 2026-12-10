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
    @State private var selectedPickerItem: PhotosPickerItem?
    @State private var activeEditorSource: RAWEditorSource?
    @State private var showLivePhotoStudio: Bool = false
    @State private var showFilesImporter: Bool = false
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
                VStack(spacing: 18) {
                    heroCard
                    livePhotoCard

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
            .onAppear {
                refreshCachedFiles()
                if writePhoneGPS { locationProvider.startUpdating() }
            }
            .onDisappear {
                locationProvider.stopUpdating()
            }
            .onChange(of: selectedPickerItem) { _, newItem in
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
                .presentationBackground(Color.black)
                .preferredColorScheme(.dark)
            }
            .fullScreenCover(isPresented: $showLivePhotoStudio) {
                LivePhotoStudioView(onClose: { showLivePhotoStudio = false })
                    .presentationBackground(Color.black)
                    .preferredColorScheme(.dark)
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

    private var livePhotoCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                        .frame(width: 48, height: 48)
                    Image(systemName: "livephoto")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(.primary)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("视频转 Live 实况图")
                        .font(.headline)
                    Text("单画面 / 三格横屏合并竖屏 · .cube LUT · 本机分辨率")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Button {
                showLivePhotoStudio = true
            } label: {
                Label("制作 Live 实况图", systemImage: "rectangle.split.1x2")
            }
            .buttonStyle(AppleSecondaryPillStyle())
        }
        .padding(18)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(AppleTheme.hairline, lineWidth: 0.5)
        )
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

            // 1. Best path: fetch exact PHAsset & extract untouched 14-bit .ARW resource via PHAssetResourceManager
            if let assetID = item.itemIdentifier {
                let authStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                if authStatus == .authorized || authStatus == .limited {
                    let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil)
                    if let asset = fetched.firstObject {
                        let resources = PHAssetResource.assetResources(for: asset)
                        // Prefer .arw / RAW resource over rendered JPEG if both exist (RAW+JPEG pair or ARW original)
                        let rawRes = resources.first { res in
                            let ext = (res.originalFilename as NSString).pathExtension.lowercased()
                            return ext == "arw" || ext == "dng" || ext == "raw" || res.type == .alternatePhoto
                        } ?? resources.first { $0.type == .photo } ?? resources.first

                        if let targetRes = rawRes {
                            let fileName = targetRes.originalFilename.isEmpty ? "photo.arw" : targetRes.originalFilename
                            let destURL = Self.rawCacheDirectory.appendingPathComponent(fileName)
                            if FileManager.default.fileExists(atPath: destURL.path) {
                                try FileManager.default.removeItem(at: destURL)
                            }
                            statusBanner = "正在导出原图 \(fileName)..."
                            try await writeAssetResource(targetRes, to: destURL)
                            statusBanner = nil
                            refreshCachedFiles()
                            activeEditorSource = .localFile(destURL)
                            return
                        }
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

    private func writeAssetResource(_ resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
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
#endif
