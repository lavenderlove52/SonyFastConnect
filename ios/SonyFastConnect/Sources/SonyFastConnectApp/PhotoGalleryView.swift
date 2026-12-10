#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Photos
import SonyProtocolCore

private enum MediaFormatFilter: Int, CaseIterable {
    case all = 0
    case jpeg = 1
    case raw = 2

    var title: String {
        switch self {
        case .all:  return "全部格式"
        case .jpeg: return "仅 JPEG"
        case .raw:  return "仅 RAW"
        }
    }
}

private struct DatePhotoGroup: Identifiable {
    let id: String
    let items: [CameraMediaItem]
}

/// Native iOS Photos-style camera gallery:
/// - Clean single navigation bar (Slot menu, Filter/GPS menu, Select)
/// - Pull-to-refresh & auto-load on first visit
/// - Long-press native context menu & floating 1-tap "Import N New Photos" pill
/// - Full-screen swipeable & zoomable viewer with toast feedback
struct PhotoGalleryView: View {
    let client: (any SonyCameraClient)?
    @Binding var mediaItems: [CameraMediaItem]
    @Binding var selectedSlotFilter: Int

    @State private var visibleLimit: Int = 60
    @State private var isLoadingMedia: Bool = false
    @State private var downloadingItemKey: String?
    @State private var toastMessage: String?
    @State private var toastToken: UUID = UUID()
    @State private var cache = BoundedImageCache()
    @State private var cacheRevision: Int = 0
    @State private var loadingKeys: Set<String> = []
    @State private var pagerSelection: Int?

    // Filters & sorting
    @State private var formatFilter: MediaFormatFilter = .all
    @State private var onlyUnimported: Bool = false
    @State private var newestFirst: Bool = true

    // Multi-select & batch transfer
    @State private var isSelecting: Bool = false
    @State private var selectedKeys: Set<String> = []
    @StateObject private var importedStore = ImportedIndexStore()
    @StateObject private var batchManager = BatchTransferManager()

    // GPS geotagging
    @AppStorage("sfc.photos.writeGPS") private var writePhoneGPS: Bool = true
    @StateObject private var locationProvider = PhoneLocationProvider()

    // ARW / Photo Color Grading Studio
    @State private var rawEditorSource: RAWEditorSource?

    private let gridColumns = [
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3),
        GridItem(.flexible(), spacing: 3)
    ]

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private var hasActiveFilter: Bool {
        formatFilter != .all || onlyUnimported
    }

    private func computeFilteredItems() -> [CameraMediaItem] {
        var result = mediaItems.filter { Int($0.slot) == selectedSlotFilter }
        switch formatFilter {
        case .all:  break
        case .jpeg: result = result.filter { $0.isJPEG }
        case .raw:  result = result.filter { $0.fileExtension == "arw" }
        }
        if onlyUnimported {
            result = result.filter { !importedStore.isImported($0) }
        }
        result.sort { a, b in
            let ta = a.createdAt ?? .distantPast
            let tb = b.createdAt ?? .distantPast
            if ta != tb { return newestFirst ? (ta > tb) : (ta < tb) }
            return newestFirst ? (a.cameraPath > b.cameraPath) : (a.cameraPath < b.cameraPath)
        }
        return result
    }

    private func groupByDate(_ items: [CameraMediaItem]) -> [DatePhotoGroup] {
        var order: [String] = []
        var buckets: [String: [CameraMediaItem]] = [:]
        for item in items {
            let day = item.createdAt.map { Self.dayFormatter.string(from: $0) } ?? "未知日期"
            if buckets[day] == nil {
                order.append(day)
                buckets[day] = []
            }
            buckets[day]?.append(item)
        }
        return order.map { DatePhotoGroup(id: $0, items: buckets[$0] ?? []) }
    }

    var body: some View {
        let filtered = computeFilteredItems()
        let unimportedItems = filtered.filter { !importedStore.isImported($0) }
        let displayed = Array(filtered.prefix(visibleLimit))
        let indexByKey = Dictionary(uniqueKeysWithValues: displayed.enumerated().map { ($1.uniqueKey, $0) })
        let groups = groupByDate(displayed)

        NavigationStack {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    if batchManager.isRunning || !batchManager.queue.isEmpty || !batchManager.statusBanner.isEmpty {
                        batchProgressBanner
                            .padding(.top, 6)
                    }

                    if displayed.isEmpty {
                        emptyStateView
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10, pinnedViews: [.sectionHeaders]) {
                                ForEach(groups) { group in
                                    Section {
                                        LazyVGrid(columns: gridColumns, spacing: 3) {
                                            ForEach(group.items, id: \.uniqueKey) { item in
                                                thumbnailCell(for: item)
                                                    .task(id: item.uniqueKey) {
                                                        await loadPreviewIfNeeded(for: item, requireFull: false)
                                                    }
                                                    .onTapGesture {
                                                        if isSelecting {
                                                            toggleSelection(item)
                                                        } else if let idx = indexByKey[item.uniqueKey] {
                                                            pagerSelection = idx
                                                        }
                                                    }
                                                    .contextMenu {
                                                        Button {
                                                            Task { await downloadAndSaveOriginal(item) }
                                                        } label: {
                                                            Label("保存 \(item.fileExtension.uppercased()) 原图到相册", systemImage: "square.and.arrow.down")
                                                        }
                                                        Button {
                                                            if let idx = indexByKey[item.uniqueKey] {
                                                                pagerSelection = idx
                                                            }
                                                        } label: {
                                                            Label("全屏预览", systemImage: "arrow.up.left.and.arrow.down.right")
                                                        }
                                                        Button {
                                                            isSelecting = true
                                                            selectedKeys.insert(item.uniqueKey)
                                                        } label: {
                                                            Label("多选批量导入", systemImage: "checkmark.circle")
                                                        }
                                                        if let activeClient = client {
                                                            Button {
                                                                rawEditorSource = .cameraItem(item, activeClient)
                                                            } label: {
                                                                Label(
                                                                    item.fileExtension == "arw" ? "ARW 14-bit 调色" : "照片调色",
                                                                    systemImage: "slider.horizontal.3"
                                                                )
                                                            }
                                                        }
                                                    }
                                            }
                                        }
                                        .padding(.horizontal, 3)
                                    } header: {
                                        HStack {
                                            Text(group.id)
                                                .font(.subheadline.weight(.semibold))
                                            Text("\(group.items.count) 张")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                            Spacer()
                                            if isSelecting {
                                                Button("选当天") {
                                                    for item in group.items {
                                                        selectedKeys.insert(item.uniqueKey)
                                                    }
                                                }
                                                .font(.caption.weight(.medium))
                                            }
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(.regularMaterial)
                                    }
                                }
                            }

                            if displayed.count < filtered.count {
                                Button {
                                    visibleLimit += 60
                                } label: {
                                    Text("加载更多（\(displayed.count)/\(filtered.count)）")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .padding()
                            }

                            // Bottom clearance for floating pill
                            Color.clear.frame(height: 68)
                        }
                        .refreshable {
                            await refreshMediaList()
                        }
                    }

                    if isSelecting {
                        batchSelectionToolbar(filteredItems: filtered)
                    }
                }

                // Floating 1-tap incremental import pill
                if !isSelecting && !batchManager.isRunning && !unimportedItems.isEmpty, let activeClient = client {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        batchManager.startBatch(
                            items: unimportedItems,
                            client: activeClient,
                            indexStore: importedStore,
                            skipAlreadyImported: true,
                            gpsLocationProvider: { writePhoneGPS ? locationProvider.latestLocation : nil }
                        )
                    } label: {
                        Label("一键导入 \(unimportedItems.count) 张新照片", systemImage: "square.and.arrow.down.on.square.fill")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 18)
                            .padding(.vertical, 11)
                    }
                    .buttonStyle(.borderedProminent)
                    .clipShape(Capsule())
                    .shadow(color: .black.opacity(0.22), radius: 8, y: 4)
                    .padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                // Subtle floating toast banner at top
                if let toast = toastMessage {
                    VStack {
                        Text(toast)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.black.opacity(0.8))
                            .clipShape(Capsule())
                            .padding(.top, 8)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }
            }
            .navigationTitle("相册")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Picker("选择卡槽", selection: $selectedSlotFilter) {
                            Text("卡槽 1").tag(1)
                            Text("卡槽 2").tag(2)
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text("卡槽 \(selectedSlotFilter)")
                                .font(.subheadline.weight(.semibold))
                            Image(systemName: "chevron.down")
                                .font(.caption2)
                        }
                    }
                    .disabled(batchManager.isRunning)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Section("格式筛选") {
                            ForEach(MediaFormatFilter.allCases, id: \.rawValue) { f in
                                Button {
                                    formatFilter = f
                                } label: {
                                    if formatFilter == f {
                                        Label(f.title, systemImage: "checkmark")
                                    } else {
                                        Text(f.title)
                                    }
                                }
                            }
                        }

                        Section("显示与排序") {
                            Button {
                                onlyUnimported.toggle()
                            } label: {
                                Label("仅看未导入照片", systemImage: onlyUnimported ? "checkmark.circle.fill" : "circle")
                            }
                            Button {
                                newestFirst.toggle()
                            } label: {
                                Label(newestFirst ? "当前：最新优先" : "当前：最早优先", systemImage: "arrow.up.arrow.down")
                            }
                        }

                        Section("定位信息") {
                            Button {
                                writePhoneGPS.toggle()
                                if writePhoneGPS { locationProvider.startUpdating() } else { locationProvider.stopUpdating() }
                            } label: {
                                Label(
                                    writePhoneGPS ? "写手机 GPS：已开启" : "写手机 GPS：已关闭",
                                    systemImage: writePhoneGPS ? "location.fill" : "location.slash"
                                )
                            }
                            if writePhoneGPS {
                                Text(locationProvider.coordinateSummary)
                            }
                        }

                        Section {
                            Button {
                                Task { await refreshMediaList() }
                            } label: {
                                Label("重新读取卡槽", systemImage: "arrow.clockwise")
                            }
                            .disabled(client == nil || isLoadingMedia)
                        }
                    } label: {
                        Image(systemName: hasActiveFilter ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }

                    if !filtered.isEmpty {
                        Button(isSelecting ? "完成" : "选择") {
                            isSelecting.toggle()
                            if !isSelecting { selectedKeys.removeAll() }
                        }
                        .disabled(batchManager.isRunning)
                    }
                }
            }
            .onChange(of: selectedSlotFilter) { _, _ in
                selectedKeys.removeAll()
                if client != nil {
                    Task { await refreshMediaList() }
                }
            }
            .onAppear {
                if writePhoneGPS { locationProvider.startUpdating() }
                if client != nil && mediaItems.filter({ Int($0.slot) == selectedSlotFilter }).isEmpty && !isLoadingMedia {
                    Task { await refreshMediaList() }
                }
            }
            .onDisappear {
                locationProvider.stopUpdating()
            }
            .fullScreenCover(isPresented: Binding(
                get: { pagerSelection != nil },
                set: { if !$0 { pagerSelection = nil } }
            )) {
                if let startIndex = pagerSelection {
                    SwipePhotoViewer(
                        items: displayed,
                        initialIndex: startIndex,
                        cache: cache,
                        cacheRevision: cacheRevision,
                        downloadingItemKey: downloadingItemKey,
                        toastMessage: toastMessage,
                        importedStore: importedStore,
                        onLoadPreview: { item in
                            await loadPreviewIfNeeded(for: item, requireFull: true)
                        },
                        onDownload: { item in
                            await downloadAndSaveOriginal(item)
                        },
                        onOpenColorEditor: { item in
                            guard let activeClient = client else { return }
                            pagerSelection = nil
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                rawEditorSource = .cameraItem(item, activeClient)
                            }
                        },
                        onClose: {
                            pagerSelection = nil
                        }
                    )
                }
            }
            .fullScreenCover(item: $rawEditorSource) { editorSrc in
                RAWColorEditorView(
                    source: editorSrc,
                    gpsLocation: writePhoneGPS ? locationProvider.latestLocation : nil,
                    onClose: { rawEditorSource = nil }
                )
                .presentationBackground(Color.black)
                .preferredColorScheme(.dark)
            }
            .onChange(of: client == nil) { _, isDisconnected in
                if isDisconnected {
                    batchManager.cancel()
                    cache.clearAll()
                    loadingKeys.removeAll()
                    selectedKeys.removeAll()
                    isSelecting = false
                    pagerSelection = nil
                }
            }
        }
    }

    // MARK: - Subviews

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Spacer()
            if isLoadingMedia {
                ProgressView("正在读取卡槽 \(selectedSlotFilter)...")
            } else {
                Image(systemName: client == nil ? "wifi.slash" : "photo.on.rectangle.angled")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                Text(client == nil ? "请先在“相机”页一键连接 A7M5" : (hasActiveFilter ? "当前筛选条件下没有照片" : "当前卡槽暂无照片"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if client != nil {
                    Button(hasActiveFilter ? "重置筛选" : "重新读取") {
                        if hasActiveFilter {
                            formatFilter = .all
                            onlyUnimported = false
                        } else {
                            Task { await refreshMediaList() }
                        }
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
    }

    private var batchProgressBanner: some View {
        VStack(spacing: 6) {
            HStack {
                Text(batchManager.statusBanner)
                    .font(.caption.weight(.medium))
                    .lineLimit(2)
                Spacer()
                if batchManager.isRunning {
                    Button("取消", role: .destructive) {
                        batchManager.cancel()
                    }
                    .font(.caption)
                } else {
                    if !batchManager.failedItems.isEmpty, let client {
                        Button("重试失败 (\(batchManager.failedItems.count))") {
                            batchManager.retryFailed(
                                client: client,
                                indexStore: importedStore,
                                gpsLocationProvider: { writePhoneGPS ? locationProvider.latestLocation : nil }
                            )
                        }
                        .font(.caption.weight(.semibold))
                    }
                    Button {
                        batchManager.clearFinished()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if batchManager.isRunning && !batchManager.queue.isEmpty {
                ProgressView(value: batchManager.progressFraction)
                    .tint(.blue)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
        .padding(.bottom, 6)
    }

    private func batchSelectionToolbar(filteredItems: [CameraMediaItem]) -> some View {
        let selectedItems = filteredItems.filter { selectedKeys.contains($0.uniqueKey) }
        return HStack(spacing: 10) {
            Button("全选未导入") {
                let unimported = filteredItems.filter { !importedStore.isImported($0) }
                selectedKeys = Set(unimported.map(\.uniqueKey))
            }
            .font(.caption)
            .buttonStyle(.bordered)

            Spacer()

            Button {
                guard let client, !selectedItems.isEmpty else { return }
                isSelecting = false
                selectedKeys.removeAll()
                batchManager.startBatch(
                    items: selectedItems,
                    client: client,
                    indexStore: importedStore,
                    skipAlreadyImported: false,
                    gpsLocationProvider: { writePhoneGPS ? locationProvider.latestLocation : nil }
                )
            } label: {
                Label("批量导入 (\(selectedItems.count))", systemImage: "square.and.arrow.down.on.square")
                    .font(.subheadline.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .disabled(selectedItems.isEmpty || client == nil || batchManager.isRunning)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private func thumbnailCell(for item: CameraMediaItem) -> some View {
        let _ = cacheRevision
        let isPicked = selectedKeys.contains(item.uniqueKey)
        let imported = importedStore.isImported(item)

        ZStack {
            Rectangle()
                .fill(Color.secondary.opacity(0.15))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let img = cache.gridImage(for: item.uniqueKey) {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                    } else if loadingKeys.contains(item.uniqueKey) {
                        ProgressView().scaleEffect(0.75)
                    } else {
                        Image(systemName: "photo").foregroundStyle(.secondary.opacity(0.5))
                    }
                }
                .clipped()

            VStack {
                HStack {
                    if isSelecting {
                        Image(systemName: isPicked ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(isPicked ? .blue : .white)
                            .shadow(radius: 2)
                            .padding(4)
                    } else if imported {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
                            .background(Circle().fill(.white).padding(1))
                            .padding(4)
                    }
                    Spacer()
                }
                Spacer()
                HStack {
                    Spacer()
                    Text(item.fileExtension.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(item.isJPEG ? Color.blue.opacity(0.85) : Color.black.opacity(0.65))
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }

            if isPicked && isSelecting {
                RoundedRectangle(cornerRadius: 3)
                    .stroke(Color.blue, lineWidth: 3)
            }

            if downloadingItemKey == item.uniqueKey {
                Color.black.opacity(0.45)
                ProgressView().tint(.white)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
    }

    // MARK: - Actions

    private func toggleSelection(_ item: CameraMediaItem) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if selectedKeys.contains(item.uniqueKey) {
            selectedKeys.remove(item.uniqueKey)
        } else {
            selectedKeys.insert(item.uniqueKey)
        }
    }

    @MainActor
    private func showToast(_ text: String) {
        let token = UUID()
        toastToken = token
        withAnimation { toastMessage = text }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if toastToken == token {
                withAnimation { toastMessage = nil }
            }
        }
    }

    @MainActor
    private func refreshMediaList() async {
        guard let client else { return }
        let slot = UInt32(selectedSlotFilter)
        isLoadingMedia = true
        defer { isLoadingMedia = false }
        visibleLimit = 60
        do {
            let items = try await client.listContents(slot: slot)
            guard UInt32(selectedSlotFilter) == slot else { return }
            mediaItems = items
        } catch {
            showToast("读取卡槽失败：\(error.localizedDescription)")
        }
    }

    @MainActor
    private func loadPreviewIfNeeded(for item: CameraMediaItem, requireFull: Bool) async {
        let key = item.uniqueKey
        let alreadyHave = requireFull ? (cache.fullImage(for: key) != nil) : (cache.gridImage(for: key) != nil)
        guard downloadingItemKey == nil,
              !batchManager.isRunning,
              !alreadyHave,
              !loadingKeys.contains(key),
              let client else {
            return
        }
        loadingKeys.insert(key)
        defer { loadingKeys.remove(key) }
        do {
            let raw = try await client.fetchScreennail(item: item)
            guard !raw.isEmpty, !Task.isCancelled else { return }
            if requireFull {
                if let full = await BoundedImageCache.decodeOffMain(data: raw, maxPixelSize: 1620) {
                    cache.storeFull(full, for: key)
                }
                if cache.gridImage(for: key) == nil,
                   let grid = await BoundedImageCache.decodeOffMain(data: raw, maxPixelSize: 360) {
                    cache.storeGrid(grid, for: key)
                }
            } else {
                if let grid = await BoundedImageCache.decodeOffMain(data: raw, maxPixelSize: 360) {
                    cache.storeGrid(grid, for: key)
                }
            }
            cacheRevision &+= 1
        } catch is CancellationError {
            // Normal when cell scrolls offscreen
        } catch {
            print("[SonyFastConnect][Preview] \(item.displayFileName) failed: \(error.localizedDescription)")
        }
    }

    @MainActor
    private func downloadAndSaveOriginal(_ item: CameraMediaItem) async {
        guard let client else { return }

        let disk = BatchTransferManager.checkAvailableDiskSpace(requiredBytes: item.sizeBytes)
        guard disk.ok else {
            showToast("手机剩余空间不足")
            return
        }

        downloadingItemKey = item.uniqueKey
        defer { downloadingItemKey = nil }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sfc-\(UUID().uuidString)-\(item.displayFileName)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        showToast("正在下载 \(item.displayFileName)...")
        do {
            _ = try await client.downloadOriginal(item: item, destinationURL: tempURL)

            let auth = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard auth == .authorized || auth == .limited else {
                showToast("未授予相册添加权限，请在设置开启")
                return
            }

            let gpsLocation = writePhoneGPS ? locationProvider.latestLocation : nil
            let resType: PHAssetResourceType = item.isVideo ? .video : .photo
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: resType, fileURL: tempURL, options: nil)
                if let gpsLocation {
                    req.location = gpsLocation
                }
            }
            importedStore.markImported(item)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            let gpsTag = gpsLocation != nil ? "（已写 GPS）" : ""
            showToast("已保存 \(item.displayFileName)\(gpsTag)")
        } catch {
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            showToast("保存失败：\(error.localizedDescription)")
        }
    }
}

private struct SwipePhotoViewer: View {
    let items: [CameraMediaItem]
    @State private var currentIndex: Int
    let cache: BoundedImageCache
    let cacheRevision: Int
    let downloadingItemKey: String?
    let toastMessage: String?
    @ObservedObject var importedStore: ImportedIndexStore
    let onLoadPreview: (CameraMediaItem) async -> Void
    let onDownload: (CameraMediaItem) async -> Void
    let onOpenColorEditor: (CameraMediaItem) -> Void
    let onClose: () -> Void

    init(
        items: [CameraMediaItem],
        initialIndex: Int,
        cache: BoundedImageCache,
        cacheRevision: Int,
        downloadingItemKey: String?,
        toastMessage: String?,
        importedStore: ImportedIndexStore,
        onLoadPreview: @escaping (CameraMediaItem) async -> Void,
        onDownload: @escaping (CameraMediaItem) async -> Void,
        onOpenColorEditor: @escaping (CameraMediaItem) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.items = items
        self._currentIndex = State(initialValue: initialIndex)
        self.cache = cache
        self.cacheRevision = cacheRevision
        self.downloadingItemKey = downloadingItemKey
        self.toastMessage = toastMessage
        self.importedStore = importedStore
        self.onLoadPreview = onLoadPreview
        self.onDownload = onDownload
        self.onOpenColorEditor = onOpenColorEditor
        self.onClose = onClose
    }

    private var currentItem: CameraMediaItem? {
        guard items.indices.contains(currentIndex) else { return nil }
        return items[currentIndex]
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(items.enumerated()), id: \.element.uniqueKey) { index, item in
                    ZoomablePhotoPage(
                        item: item,
                        image: cache.fullImage(for: item.uniqueKey) ?? cache.gridImage(for: item.uniqueKey),
                        revision: cacheRevision
                    )
                    .tag(index)
                    .task(id: item.uniqueKey) {
                        await onLoadPreview(item)
                    }
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: currentIndex) { _, newIndex in
                let targets = [newIndex, newIndex + 1, newIndex - 1].filter { items.indices.contains($0) }
                Task {
                    for idx in targets {
                        await onLoadPreview(items[idx])
                    }
                }
            }

            VStack {
                HStack {
                    Button { onClose() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.9))
                    }
                    Spacer()
                    if let item = currentItem {
                        VStack(spacing: 2) {
                            HStack(spacing: 4) {
                                Text(item.displayFileName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                if importedStore.isImported(item) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }
                            Text("\(currentIndex + 1) / \(items.count) • \(item.formattedSize)")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    Spacer()
                    Color.clear.frame(width: 28, height: 28)
                }
                .padding()
                .background(.black.opacity(0.45))

                Spacer()

                if let item = currentItem {
                    VStack(spacing: 8) {
                        if let toast = toastMessage {
                            Text(toast)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.9))
                                .multilineTextAlignment(.center)
                        }
                        HStack(spacing: 12) {
                            Button {
                                onOpenColorEditor(item)
                            } label: {
                                Label(
                                    item.fileExtension == "arw" ? "ARW 调色" : "调色",
                                    systemImage: "slider.horizontal.3"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(AppleGlassPillStyle(highlighted: false))
                            .disabled(downloadingItemKey != nil)

                            Button {
                                Task { await onDownload(item) }
                            } label: {
                                if downloadingItemKey == item.uniqueKey {
                                    ProgressView()
                                        .tint(.black)
                                        .frame(maxWidth: .infinity)
                                } else {
                                    Label(
                                        importedStore.isImported(item)
                                            ? "再存 \(item.fileExtension.uppercased())"
                                            : "保存 \(item.fileExtension.uppercased())",
                                        systemImage: "square.and.arrow.down"
                                    )
                                    .frame(maxWidth: .infinity)
                                }
                            }
                            .buttonStyle(AppleGlassPillStyle(highlighted: true))
                            .disabled(downloadingItemKey != nil)
                        }
                    }
                    .padding()
                    .background(.black.opacity(0.55))
                }
            }
        }
    }
}

private struct ZoomablePhotoPage: View {
    let item: CameraMediaItem
    let image: UIImage?
    let revision: Int
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    var body: some View {
        let _ = revision
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                scale = max(1.0, min(4.0, lastScale * value))
                            }
                            .onEnded { _ in
                                lastScale = scale
                            }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            if scale > 1.05 {
                                scale = 1.0
                                lastScale = 1.0
                            } else {
                                scale = 2.5
                                lastScale = 2.5
                            }
                        }
                    }
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
#endif
