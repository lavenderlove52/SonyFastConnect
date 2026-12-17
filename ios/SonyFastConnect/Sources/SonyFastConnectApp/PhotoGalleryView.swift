#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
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
    @ObservedObject var batchManager: BatchTransferManager
    let cache: BoundedImageCache
    let isGalleryActive: Bool

    @State private var visibleLimit: Int = 60
    @State private var isLoadingMedia: Bool = false
    @State private var downloadingItemKey: String?
    @State private var toastMessage: String?
    @State private var toastToken: UUID = UUID()
    @State private var previewScheduler = CameraPreviewScheduler()
    @State private var schedulerPauseGen: UInt64 = 0
    @State private var inFlightFullLoads: [String: Task<UIImage?, Never>] = [:]
    @State private var pagerSelection: Int?

    // Memoized derived gallery lists (avoid recomputing filter/sort/DateFormatter on unrelated state changes)
    @State private var cachedFiltered: [CameraMediaItem] = []
    @State private var cachedUnimported: [CameraMediaItem] = []
    @State private var cachedDisplayed: [CameraMediaItem] = []
    @State private var cachedIndexByKey: [String: Int] = [:]
    @State private var cachedGroups: [DatePhotoGroup] = []

    // Date jump & drag multi-select
    @State private var showDateJumper: Bool = false
    @State private var pendingJumpDay: String?
    @State private var frameBook = GalleryFrameBook()
    @State private var isDragSelecting: Bool = false
    private static let gallerySpace = "sfc.gallery.scroll"

    // Filters & sorting
    @State private var formatFilter: MediaFormatFilter = .all
    @State private var onlyUnimported: Bool = false
    @State private var newestFirst: Bool = true

    // Multi-select & batch transfer
    @State private var isSelecting: Bool = false
    @State private var selectedKeys: Set<String> = []
    @StateObject private var importedStore = ImportedIndexStore()
    @State private var libraryIndex: PhotoLibraryIndex?
    @State private var libraryIndexVersion: Int = 0

    // GPS geotagging
    @AppStorage("sfc.photos.writeGPS") private var writePhoneGPS: Bool = true
    @StateObject private var locationProvider = PhoneLocationProvider()

    // ARW / Photo Color Grading Studio
    @State private var rawEditorSource: RAWEditorSource?
    @State private var pendingEditorSource: RAWEditorSource?
    // Parsed EXIF per media uniqueKey (extracted from screennail or downloaded original)
    @State private var exifByKey: [String: PhotoEXIFInfo] = [:]
    @State private var noEXIFKeys: Set<String> = []

    private var isBatchActive: Bool {
        batchManager.isRunning || batchManager.isPausedForLiveView
    }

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

    /// `importedStore` 只记录本 App 保存过的文件；相册里由其他 App 导入的文件
    /// 只作为当前会话的内存快照存在，二者都不能混写成一个持久标记。
    private func isAlreadyImported(_ item: CameraMediaItem) -> Bool {
        importedStore.isImported(item) || (libraryIndex?.contains(item) ?? false)
    }

    private func computeFilteredItems() -> [CameraMediaItem] {
        var result = mediaItems.filter { Int($0.slot) == selectedSlotFilter }
        switch formatFilter {
        case .all:  break
        case .jpeg: result = result.filter { $0.isJPEG }
        case .raw:  result = result.filter { $0.fileExtension == "arw" }
        }
        if onlyUnimported {
            result = result.filter { !isAlreadyImported($0) }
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
            let day = dayKey(for: item)
            if buckets[day] == nil {
                order.append(day)
                buckets[day] = []
            }
            buckets[day]?.append(item)
        }
        return order.map { DatePhotoGroup(id: $0, items: buckets[$0] ?? []) }
    }

    private func dayKey(for item: CameraMediaItem) -> String {
        item.createdAt.map { Self.dayFormatter.string(from: $0) } ?? "未知日期"
    }

    @MainActor
    private func recomputeDerivedState() {
        let filtered = computeFilteredItems()
        let unimported = filtered.filter { !isAlreadyImported($0) }
        let displayed = Array(filtered.prefix(visibleLimit))
        let indexByKey = Dictionary(uniqueKeysWithValues: displayed.enumerated().map { ($1.uniqueKey, $0) })
        let groups = groupByDate(displayed)
        cachedFiltered = filtered
        cachedUnimported = unimported
        cachedDisplayed = displayed
        cachedIndexByKey = indexByKey
        cachedGroups = groups
    }

    @MainActor
    private func syncSchedulerState() {
        schedulerPauseGen &+= 1
        let gen = schedulerPauseGen
        let shouldPause = !isGalleryActive || batchManager.isRunning || downloadingItemKey != nil
        Task { await previewScheduler.setPaused(shouldPause, generation: gen) }
    }

    var body: some View {
        let filtered = cachedFiltered
        let unimportedItems = cachedUnimported
        let displayed = cachedDisplayed
        let indexByKey = cachedIndexByKey
        let groups = cachedGroups

        NavigationStack {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    if batchManager.isRunning || batchManager.isPausedForLiveView || !batchManager.queue.isEmpty || !batchManager.statusBanner.isEmpty {
                        batchProgressBanner
                            .padding(.top, 6)
                    }

                    if displayed.isEmpty {
                        emptyStateView
                    } else {
                        ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 10, pinnedViews: [.sectionHeaders]) {
                                ForEach(groups) { group in
                                    Section {
                                        LazyVGrid(columns: gridColumns, spacing: 3) {
                                            ForEach(group.items, id: \.uniqueKey) { item in
                                                ThumbnailCellView(
                                                    item: item,
                                                    initialImage: cache.gridImage(for: ThumbnailCacheKey.memoryKey(for: item)),
                                                    isSelecting: isSelecting,
                                                    isPicked: selectedKeys.contains(item.uniqueKey),
                                                    isImported: isAlreadyImported(item),
                                                    isDownloading: downloadingItemKey == item.uniqueKey,
                                                    isTransferIdle: !batchManager.isRunning && downloadingItemKey == nil,
                                                    loadGridImage: { await loadGridThumbnail(for: item) }
                                                )
                                                    .onTapGesture {
                                                        if isSelecting {
                                                            toggleSelection(item)
                                                        } else if let idx = indexByKey[item.uniqueKey] {
                                                            pagerSelection = idx
                                                        }
                                                    }
                                                    .background {
                                                        if isSelecting {
                                                            GeometryReader { geo in
                                                                Color.clear.preference(
                                                                    key: GalleryCellFrameKey.self,
                                                                    value: [item.uniqueKey: geo.frame(in: .named(Self.gallerySpace))]
                                                                )
                                                            }
                                                        }
                                                    }
                                                    .modifier(SelectDragModifier(
                                                        isEnabled: isSelecting,
                                                        gesture: dragSelectGesture(for: item)
                                                    ))
                                                    .contentShape(Rectangle())
                                                    .modifier(SelectAwareContextMenu(isEnabled: !isSelecting) {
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
                                                    })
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
                                        .id(group.id)
                                        .onAppear {
                                            if pendingJumpDay == group.id {
                                                pendingJumpDay = nil
                                                withAnimation(.easeInOut(duration: 0.28)) {
                                                    proxy.scrollTo(group.id, anchor: .top)
                                                }
                                            }
                                        }
                                    }
                                }
                            }

                            if displayed.count < filtered.count {
                                Button {
                                    visibleLimit += 60
                                } label: {
                                    Text("加载更多（\(displayed.count)/\(filtered.count)）")
                                }
                                .buttonStyle(AppleSecondaryPillStyle())
                                .padding(.horizontal, 20)
                                .padding(.vertical, 12)
                            }

                            // Bottom clearance for floating pill
                            Color.clear.frame(height: 68)
                        }
                        .refreshable {
                            await refreshMediaList()
                        }
                        .coordinateSpace(name: Self.gallerySpace)
                        .onPreferenceChange(GalleryCellFrameKey.self) { frameBook.frames = $0 }
                        .onChange(of: pendingJumpDay) { day in
                            guard let day else { return }
                            // Best-effort early scroll; the header's onAppear is the reliable path.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                                guard pendingJumpDay == day else { return }
                                withAnimation(.easeInOut(duration: 0.28)) {
                                    proxy.scrollTo(day, anchor: .top)
                                }
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                                if pendingJumpDay == day { pendingJumpDay = nil }
                            }
                        }
                        }
                    }

                    if isSelecting {
                        batchSelectionToolbar(filteredItems: filtered)
                    }
                }

                // Floating 1-tap incremental import pill
                if !isSelecting && !batchManager.isRunning && !batchManager.isPausedForLiveView && !unimportedItems.isEmpty, let activeClient = client {
                    Button {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        resetSelectDragState()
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
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(Color.primary)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .shadow(color: .black.opacity(0.20), radius: 10, y: 4)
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
                    .disabled(isBatchActive)
                }

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        showDateJumper = true
                    } label: {
                        Image(systemName: "calendar")
                    }
                    .disabled(filtered.isEmpty)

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
                            if !isSelecting {
                                selectedKeys.removeAll()
                                resetSelectDragState()
                            }
                        }
                        .disabled(isBatchActive)
                    }
                }
            }
            .onChange(of: selectedSlotFilter) { _ in
                selectedKeys.removeAll()
                resetSelectDragState()
                recomputeDerivedState()
                if client != nil {
                    Task { await refreshMediaList() }
                }
            }
            .onChange(of: mediaItems) { _ in recomputeDerivedState() }
            .onChange(of: formatFilter) { _ in recomputeDerivedState() }
            .onChange(of: onlyUnimported) { _ in recomputeDerivedState() }
            .onChange(of: newestFirst) { _ in recomputeDerivedState() }
            .onChange(of: visibleLimit) { _ in recomputeDerivedState() }
            .onChange(of: importedStore.importedKeys) { _ in recomputeDerivedState() }
            .onChange(of: libraryIndexVersion) { _ in recomputeDerivedState() }
            .onChange(of: isGalleryActive) { _ in syncSchedulerState() }
            .onChange(of: batchManager.isRunning) { _ in syncSchedulerState() }
            .onChange(of: downloadingItemKey) { _ in syncSchedulerState() }
            .sheet(isPresented: $showDateJumper) {
                DateJumpSheet(items: filtered) { day in
                    jumpToDate(day, in: filtered)
                }
            }
            .onAppear {
                recomputeDerivedState()
                syncSchedulerState()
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
            ), onDismiss: {
                if let next = pendingEditorSource {
                    pendingEditorSource = nil
                    rawEditorSource = next
                }
            }) {
                if let startIndex = pagerSelection {
                    SwipePhotoViewer(
                        items: displayed,
                        initialIndex: startIndex,
                        cache: cache,
                        exifByKey: exifByKey,
                        noEXIFKeys: noEXIFKeys,
                        downloadingItemKey: downloadingItemKey,
                        toastMessage: toastMessage,
                        importedStore: importedStore,
                        onLoadFullPreview: { item, priority in
                            await loadFullPreview(for: item, priority: priority)
                        },
                        onDownload: { item in
                            await downloadAndSaveOriginal(item)
                        },
                        onOpenColorEditor: { item in
                            guard let activeClient = client else { return }
                            pendingEditorSource = .cameraItem(item, activeClient)
                            pagerSelection = nil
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
                .darkPresentationBackground()
                .preferredColorScheme(.dark)
            }
            .onChange(of: client == nil) { isDisconnected in
                if isDisconnected {
                    batchManager.cancel()
                    // Keep RAM & disk caches across brief Wi-Fi drops (keyed by stable content fingerprint).
                    exifByKey.removeAll()
                    noEXIFKeys.removeAll()
                    inFlightFullLoads.values.forEach { $0.cancel() }
                    inFlightFullLoads.removeAll()
                    selectedKeys.removeAll()
                    isSelecting = false
                    pagerSelection = nil
                    resetSelectDragState()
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
                    .buttonStyle(AppleSecondaryPillStyle())
                    .fixedSize()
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
                if isBatchActive {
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
        let unimportedKeys = Set(filteredItems.filter { !isAlreadyImported($0) }.map(\.uniqueKey))
        let allUnimportedSelected = !unimportedKeys.isEmpty && unimportedKeys.isSubset(of: selectedKeys)

        return HStack(spacing: 8) {
            if !selectedKeys.isEmpty {
                Button("取消选择") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedKeys.removeAll()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.08))
                .clipShape(Capsule())
            }

            if !allUnimportedSelected && !unimportedKeys.isEmpty {
                Button("全选未导入") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedKeys.formUnion(unimportedKeys)
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.08))
                .clipShape(Capsule())
            } else if selectedKeys.isEmpty && !filteredItems.isEmpty {
                Button("全选") {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    selectedKeys = Set(filteredItems.map(\.uniqueKey))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 13)
                .padding(.vertical, 9)
                .background(Color.primary.opacity(0.08))
                .clipShape(Capsule())
            }

            Spacer()

            Button {
                guard let client, !selectedItems.isEmpty else { return }
                isSelecting = false
                selectedKeys.removeAll()
                resetSelectDragState()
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
                    .foregroundStyle(Color(uiColor: .systemBackground))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(Color.primary.opacity(selectedItems.isEmpty || client == nil || isBatchActive ? 0.35 : 1.0))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(selectedItems.isEmpty || client == nil || isBatchActive)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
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

    // MARK: - Date Jump & Drag Select

    private func jumpToDate(_ day: String, in items: [CameraMediaItem]) {
        if let lastIndex = items.lastIndex(where: { dayKey(for: $0) == day }) {
            visibleLimit = max(visibleLimit, lastIndex + 1)
        }
        pendingJumpDay = day
    }

    private func dragSelectGesture(for item: CameraMediaItem) -> some Gesture {
        LongPressGesture(minimumDuration: 0.4)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(Self.gallerySpace)))
            .onChanged { value in
                switch value {
                case .first(true):
                    // Reset any stale coordinate from a previously cancelled gesture.
                    frameBook.lastPoint = nil
                case .second(true, let drag):
                    if !isDragSelecting {
                        isDragSelecting = true
                        frameBook.lastPoint = drag?.location
                        insertSelection(item.uniqueKey)
                    }
                    if let drag {
                        selectItems(at: drag.location)
                    }
                default:
                    break
                }
            }
            .onEnded { _ in
                isDragSelecting = false
                frameBook.lastPoint = nil
            }
    }

    private func insertSelection(_ key: String) {
        if selectedKeys.insert(key).inserted {
            UISelectionFeedbackGenerator().selectionChanged()
        }
    }

    private func selectItems(at point: CGPoint) {
        let previous = frameBook.lastPoint ?? point
        frameBook.lastPoint = point
        let dx = point.x - previous.x
        let dy = point.y - previous.y
        let steps = max(1, Int(max(abs(dx), abs(dy)) / 8))
        for step in 0...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let sample = CGPoint(x: previous.x + dx * t, y: previous.y + dy * t)
            for (key, frame) in frameBook.frames where frame.contains(sample) {
                insertSelection(key)
            }
        }
    }

    private func resetSelectDragState() {
        frameBook.frames = [:]
        frameBook.lastPoint = nil
        isDragSelecting = false
        pendingJumpDay = nil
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
        resetSelectDragState()
        let slot = UInt32(selectedSlotFilter)
        isLoadingMedia = true
        defer { isLoadingMedia = false }
        visibleLimit = 60
        do {
            let items = try await client.listContents(slot: slot)
            guard UInt32(selectedSlotFilter) == slot else { return }
            mediaItems = items
            exifByKey.removeAll()
            noEXIFKeys.removeAll()
            recomputeDerivedState()
            // 照片库扫描在后台进行，按拍摄日期区间 SQLite 谓词过滤（<5ms）。
            Task { await refreshLibraryIndex() }
        } catch {
            showToast("读取卡槽失败：\(error.localizedDescription)")
        }
    }

    /// 记录照片库中已存在的相机条目（例如 Creators' App 导入的），
    /// 仅保存在内存里；不写入持久导入索引，避免把"相册里存在"误当成"本 App 已导入"。
    @MainActor
    private func refreshLibraryIndex() async {
        guard PhotoLibraryImporter.hasReadAccess() else { return }
        libraryIndex = await PhotoLibraryImporter.buildIndex(for: mediaItems)
        libraryIndexVersion &+= 1
    }

    /// Two-tier grid thumbnail loader:
    /// RAM cache -> Persistent Disk cache (available even during active transfers) -> LIFO `fetchThumbnail`.
    @MainActor
    private func loadGridThumbnail(for item: CameraMediaItem) async -> UIImage? {
        let memKey = ThumbnailCacheKey.memoryKey(for: item)
        if let cached = cache.gridImage(for: memKey) {
            return cached
        }

        // Check persistent disk cache first (works with 0 camera I/O even while transferring).
        let thumbDiskKey = ThumbnailCacheKey.diskKey(for: item, tier: .thumb)
        if let thumbDiskKey, let diskData = await ThumbnailDiskCache.shared.load(diskKey: thumbDiskKey) {
            if let img = await BoundedImageCache.decodeOffMain(data: diskData, maxPixelSize: 360) {
                cache.storeGrid(img, for: memKey)
                return img
            }
        }

        guard downloadingItemKey == nil,
              !batchManager.isRunning,
              let client else {
            return nil
        }

        do {
            let raw = try await previewScheduler.run(priority: .visibleGrid) {
                try await client.fetchThumbnail(item: item)
            }
            guard !raw.isEmpty, !Task.isCancelled else { return nil }
            if let thumbDiskKey {
                Task.detached(priority: .utility) {
                    await ThumbnailDiskCache.shared.store(raw, diskKey: thumbDiskKey)
                }
            }
            if let grid = await BoundedImageCache.decodeOffMain(data: raw, maxPixelSize: 360) {
                cache.storeGrid(grid, for: memKey)
                return grid
            }
        } catch is CancellationError {
            // Normal when cell scrolls offscreen
        } catch {
            print("[SonyFastConnect][Thumb] \(item.displayFileName) failed: \(error.localizedDescription)")
        }
        return nil
    }

    /// Full-screen screennail loader (`fullScreen` or `prefetch` lane):
    /// RAM cache -> Disk `.screen` cache -> `fetchScreennail` (1620px + off-main EXIF),
    /// deduplicated per `memKey` so adjacent page mount & prefetch never double-fetch.
    @MainActor
    private func loadFullPreview(for item: CameraMediaItem, priority: CameraPreviewScheduler.Priority) async -> UIImage? {
        let memKey = ThumbnailCacheKey.memoryKey(for: item)
        if let cached = cache.fullImage(for: memKey) {
            return cached
        }
        if let existing = inFlightFullLoads[memKey] {
            return await existing.value
        }

        let task = Task<UIImage?, Never> { @MainActor in
            defer { inFlightFullLoads.removeValue(forKey: memKey) }

            let screenDiskKey = ThumbnailCacheKey.diskKey(for: item, tier: .screen)
            if let screenDiskKey, let diskData = await ThumbnailDiskCache.shared.load(diskKey: screenDiskKey) {
                let (full, exif) = await Self.decodeFullAndEXIFOffMain(data: diskData, needEXIF: exifByKey[item.uniqueKey] == nil)
                if let exif {
                    exifByKey[item.uniqueKey] = exif
                } else if !item.isVideo && exifByKey[item.uniqueKey] == nil {
                    noEXIFKeys.insert(item.uniqueKey)
                }
                if let full {
                    cache.storeFull(full, for: memKey)
                    return full
                }
            }

            guard downloadingItemKey == nil,
                  !batchManager.isRunning,
                  let client else {
                return cache.gridImage(for: memKey)
            }

            do {
                let raw = try await previewScheduler.run(priority: priority) {
                    try await client.fetchScreennail(item: item)
                }
                guard !raw.isEmpty, !Task.isCancelled else { return nil }
                if let screenDiskKey {
                    Task.detached(priority: .utility) {
                        await ThumbnailDiskCache.shared.store(raw, diskKey: screenDiskKey)
                    }
                }
                let (full, exif) = await Self.decodeFullAndEXIFOffMain(data: raw, needEXIF: exifByKey[item.uniqueKey] == nil)
                if let exif {
                    exifByKey[item.uniqueKey] = exif
                } else if !item.isVideo && exifByKey[item.uniqueKey] == nil {
                    noEXIFKeys.insert(item.uniqueKey)
                }
                if let full {
                    cache.storeFull(full, for: memKey)
                    return full
                }
            } catch is CancellationError {
                // Normal when swiping quickly
            } catch {
                print("[SonyFastConnect][Preview] \(item.displayFileName) failed: \(error.localizedDescription)")
            }
            return cache.gridImage(for: memKey)
        }
        inFlightFullLoads[memKey] = task
        return await task.value
    }

    private nonisolated static func decodeFullAndEXIFOffMain(
        data: Data,
        needEXIF: Bool
    ) async -> (UIImage?, PhotoEXIFInfo?) {
        await Task.detached(priority: .userInitiated) {
            let image = BoundedImageCache.downsample(data: data, maxPixelSize: 1620)
            let exif = needEXIF ? ImageIOEXIFReader.extract(from: data) : nil
            return (image, exif)
        }.value
    }

    @MainActor
    private func downloadAndSaveOriginal(_ item: CameraMediaItem) async {
        guard let client, downloadingItemKey == nil else { return }
        downloadingItemKey = item.uniqueKey
        defer { downloadingItemKey = nil }

        let access = await PhotoLibraryImporter.requestAccess()
        guard access.canWriteLibrary else {
            showToast("未授予相册添加权限，请在设置开启")
            return
        }

        // 「再存」表示用户明确要求重新保存本 App 之前导入过的文件，此时跳过相册去重，
        // 否则文件已在 Photos 中被删除后仍会被旧标记拦住。
        let isReSave = importedStore.isImported(item)

        if !isReSave, access.canReadLibrary {
            var index = libraryIndex
            if index == nil {
                index = await PhotoLibraryImporter.buildIndex()
                libraryIndex = index
                libraryIndexVersion &+= 1
            }
            if index?.contains(item) == true {
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                showToast("相册中已存在 \(item.displayFileName)，已跳过")
                return
            }
        }

        let disk = BatchTransferManager.checkAvailableDiskSpace(requiredBytes: item.sizeBytes)
        guard disk.ok else {
            showToast("手机剩余空间不足")
            return
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sfc-\(UUID().uuidString)-\(item.displayFileName)")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        showToast("正在下载 \(item.displayFileName)...")
        do {
            _ = try await client.downloadOriginal(item: item, destinationURL: tempURL)
            if exifByKey[item.uniqueKey] == nil, let exif = ImageIOEXIFReader.extract(from: tempURL) {
                exifByKey[item.uniqueKey] = exif
            }

            let gpsLocation = writePhoneGPS ? locationProvider.latestLocation : nil
            let album = access.canManageAlbums ? await PhotoLibraryImporter.ensureAlbum() : nil
            try await PhotoLibraryImporter.save(
                fileURL: tempURL,
                item: item,
                gps: gpsLocation,
                album: album
            )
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

/// Isolated grid cell: manages its own thumbnail & loading state so loading one image
/// never invalidates `PhotoGalleryView` or sibling cells in the `LazyVGrid`.
private struct ThumbnailCellView: View {
    let item: CameraMediaItem
    let isSelecting: Bool
    let isPicked: Bool
    let isImported: Bool
    let isDownloading: Bool
    let isTransferIdle: Bool
    let loadGridImage: () async -> UIImage?

    @State private var image: UIImage?
    @State private var isLoading: Bool = false

    init(
        item: CameraMediaItem,
        initialImage: UIImage?,
        isSelecting: Bool,
        isPicked: Bool,
        isImported: Bool,
        isDownloading: Bool,
        isTransferIdle: Bool,
        loadGridImage: @escaping () async -> UIImage?
    ) {
        self.item = item
        self._image = State(initialValue: initialImage)
        self.isSelecting = isSelecting
        self.isPicked = isPicked
        self.isImported = isImported
        self.isDownloading = isDownloading
        self.isTransferIdle = isTransferIdle
        self.loadGridImage = loadGridImage
    }

    var body: some View {
        let memKey = ThumbnailCacheKey.memoryKey(for: item)
        ZStack {
            Rectangle()
                .fill(Color.secondary.opacity(0.15))
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    if let img = image {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                    } else if isLoading {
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
                    } else if isImported {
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

            if isDownloading {
                Color.black.opacity(0.45)
                ProgressView().tint(.white)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .onChange(of: memKey) { _ in
            image = nil
        }
        .task(id: isTransferIdle ? memKey : "busy-\(memKey)") {
            guard image == nil else { return }
            isLoading = true
            let loaded = await loadGridImage()
            if !Task.isCancelled, let loaded {
                image = loaded
            }
            isLoading = false
        }
    }
}

private struct SwipePhotoViewer: View {
    let items: [CameraMediaItem]
    @State private var currentIndex: Int
    @State private var showEXIFDetail: Bool = false
    @State private var prefetchTask: Task<Void, Never>?
    let cache: BoundedImageCache
    let exifByKey: [String: PhotoEXIFInfo]
    let noEXIFKeys: Set<String>
    let downloadingItemKey: String?
    let toastMessage: String?
    @ObservedObject var importedStore: ImportedIndexStore
    let onLoadFullPreview: (CameraMediaItem, CameraPreviewScheduler.Priority) async -> UIImage?
    let onDownload: (CameraMediaItem) async -> Void
    let onOpenColorEditor: (CameraMediaItem) -> Void
    let onClose: () -> Void

    init(
        items: [CameraMediaItem],
        initialIndex: Int,
        cache: BoundedImageCache,
        exifByKey: [String: PhotoEXIFInfo],
        noEXIFKeys: Set<String>,
        downloadingItemKey: String?,
        toastMessage: String?,
        importedStore: ImportedIndexStore,
        onLoadFullPreview: @escaping (CameraMediaItem, CameraPreviewScheduler.Priority) async -> UIImage?,
        onDownload: @escaping (CameraMediaItem) async -> Void,
        onOpenColorEditor: @escaping (CameraMediaItem) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.items = items
        self._currentIndex = State(initialValue: initialIndex)
        self.cache = cache
        self.exifByKey = exifByKey
        self.noEXIFKeys = noEXIFKeys
        self.downloadingItemKey = downloadingItemKey
        self.toastMessage = toastMessage
        self.importedStore = importedStore
        self.onLoadFullPreview = onLoadFullPreview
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
                    let memKey = ThumbnailCacheKey.memoryKey(for: item)
                    ZoomablePhotoPage(
                        item: item,
                        initialImage: cache.fullImage(for: memKey) ?? cache.gridImage(for: memKey),
                        loadFullImage: {
                            let prio: CameraPreviewScheduler.Priority = (index == currentIndex) ? .fullScreen : .prefetch
                            return await onLoadFullPreview(item, prio)
                        }
                    )
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .onChange(of: currentIndex) { newIndex in
                prefetchTask?.cancel()
                let neighbors = [newIndex + 1, newIndex - 1].filter { items.indices.contains($0) }
                prefetchTask = Task {
                    for idx in neighbors {
                        if Task.isCancelled { break }
                        _ = await onLoadFullPreview(items[idx], .prefetch)
                    }
                }
            }
            .onDisappear {
                prefetchTask?.cancel()
                prefetchTask = nil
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
                .background(Color.black.opacity(0.45).ignoresSafeArea(edges: .top))

                Spacer()

                if let item = currentItem {
                    let exif = exifByKey[item.uniqueKey]
                    VStack(spacing: 8) {
                        if let exif, !exif.compactLine.isEmpty {
                            Button {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    showEXIFDetail.toggle()
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(exif.compactLine)
                                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                                            .foregroundStyle(.white.opacity(0.9))
                                        Image(systemName: showEXIFDetail ? "chevron.down" : "info.circle")
                                            .font(.caption2)
                                            .foregroundStyle(.white.opacity(0.6))
                                    }
                                    if showEXIFDetail {
                                        let details = [exif.cameraModel, exif.lensModel].filter { !$0.isEmpty }.joined(separator: " • ")
                                        if !details.isEmpty {
                                            Text(details)
                                                .font(.caption2)
                                                .foregroundStyle(.white.opacity(0.7))
                                        }
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.white.opacity(0.10))
                                .clipShape(Capsule())
                            }
                        } else if !item.isVideo && noEXIFKeys.contains(item.uniqueKey) {
                            Text("EXIF 暂不可用（预览图未含参数，下载原图后显示）")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.5))
                        }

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
    let loadFullImage: () async -> UIImage?
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0

    init(
        item: CameraMediaItem,
        initialImage: UIImage?,
        loadFullImage: @escaping () async -> UIImage?
    ) {
        self.item = item
        self._image = State(initialValue: initialImage)
        self.loadFullImage = loadFullImage
    }

    var body: some View {
        let memKey = ThumbnailCacheKey.memoryKey(for: item)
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
        .onChange(of: memKey) { _ in
            image = nil
        }
        .task(id: memKey) {
            if let loaded = await loadFullImage(), !Task.isCancelled {
                image = loaded
            }
        }
    }
}

// MARK: - Date Jump & Drag Select Support

/// Reference container so per-scroll frame updates don't invalidate the gallery body.
private final class GalleryFrameBook {
    var frames: [String: CGRect] = [:]
    var lastPoint: CGPoint?
}

private struct GalleryCellFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private struct SelectDragModifier<G: Gesture>: ViewModifier {
    let isEnabled: Bool
    let gesture: G

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.gesture(gesture)
        } else {
            content
        }
    }
}

private struct SelectAwareContextMenu<M: View>: ViewModifier {
    let isEnabled: Bool
    let menu: () -> M

    init(isEnabled: Bool, @ViewBuilder menu: @escaping () -> M) {
        self.isEnabled = isEnabled
        self.menu = menu
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            content.contextMenu { menu() }
        } else {
            content
        }
    }
}

private struct DateJumpSheet: View {
    private struct DayCountEntry: Identifiable {
        let day: String
        let count: Int
        var id: String { day }
    }

    let items: [CameraMediaItem]
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss

    private static let dayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        return df
    }()

    private var dayCounts: [DayCountEntry] {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for item in items {
            let day = item.createdAt.map { Self.dayFormatter.string(from: $0) } ?? "未知日期"
            if counts[day] == nil { order.append(day) }
            counts[day, default: 0] += 1
        }
        return order.map { DayCountEntry(day: $0, count: counts[$0] ?? 0) }
    }

    var body: some View {
        NavigationStack {
            List(dayCounts) { entry in
                Button {
                    onSelect(entry.day)
                    dismiss()
                } label: {
                    HStack {
                        Text(entry.day)
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("\(entry.count) 张")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("跳转到日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
#endif
