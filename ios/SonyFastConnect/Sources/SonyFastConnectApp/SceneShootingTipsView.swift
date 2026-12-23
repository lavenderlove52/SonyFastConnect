#if os(iOS) && canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit

struct ShootingSceneTip: Identifiable, Codable, Equatable {
    let id: String
    var title: String
    var tag: String
    var lens: String
    var exposure: String
    var whiteBalance: String
    var focus: String
    var lookOrPP: String
    var keyTips: [String]
    var isCustom: Bool = false
}

@MainActor
final class ShootingTipsStore: ObservableObject {
    static let shared = ShootingTipsStore()
    private static let customKey = "sfc.custom.shooting.tips.v1"

    @Published private(set) var customTips: [ShootingSceneTip] = []

    var allTips: [ShootingSceneTip] {
        customTips + Self.builtInTips
    }

    init() {
        load()
    }

    func add(_ tip: ShootingSceneTip) {
        customTips.insert(tip, at: 0)
        save()
    }

    func delete(_ tip: ShootingSceneTip) {
        customTips.removeAll { $0.id == tip.id }
        save()
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.customKey),
              let decoded = try? JSONDecoder().decode([ShootingSceneTip].self, from: data) else {
            return
        }
        customTips = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(customTips) {
            UserDefaults.standard.set(data, forKey: Self.customKey)
        }
    }

    /// Curated concise tips tailored for Sony α6400 / A7M5 + Sigma 16/30/56 f/1.4 + Sony 18-135 OSS.
    static let builtInTips: [ShootingSceneTip] = [
        ShootingSceneTip(
            id: "car-pov-front",
            title: "车内后排架机拍前方风景（行车 POV）",
            tag: "车拍 / 公路",
            lens: "白天首选：索尼 18-135 OSS 拧到 18mm（开 OSS 防抖压高频路面震动，更轻更稳且可微调构图）；夜晚/隧道暗光再换：适马 16mm f/1.4（开 F1.4–F2.0 压 ISO）",
            exposure: "拍视频：A/M档 F5.6～F8 · 快门 1/60s(30p) 或 1/120s(60p) · ISO 自动 · EV -0.3～-0.7 保窗外高光\n拍照片：F5.6～F8 · 快门 ≥1/500s 定格窗外风景 · ISO 自动",
            whiteBalance: "手动固定 5500K（晴天）/ 6000K（阴天），切忌 AWB（进出隧道/树荫色温会乱跳）",
            focus: "18mm + F5.6–F8 下先用 AF-S 透过玻璃对准车外 3～5m 路面/路牌合焦，立刻切 MF 锁死（切忌对焦在玻璃上，也别开广域 AF-C）",
            lookOrPP: "α6400 首选：PP10（HLG2 + 色彩模式 709，原生 ISO 125，8-bit 宽容度最佳且不易断层）；A7M5（10-bit）可用 PP8(S-Log3) 或 HLG2；完全不后期才选标准直出",
            keyTips: [
                "α6400 无机身防抖且 4K 果冻较重：18-135 务必开 OSS；若 4K 抖动明显果断切 1080p 50p/60p",
                "大晴天拍视频 1/60s 易过曝，建议加 ND8/ND16；压玻璃反光可加 CPL 偏振镜",
                "PP10 细节(Detail)建议降到 -5～-7，减少柏油路与车漆反光的数码锐化感",
                "机身自动关机温度设为「高」，并关闭 USB 供电防手机掉电过快"
            ]
        ),
        ShootingSceneTip(
            id: "day-street",
            title: "白天扫街 / 城市人文抓拍",
            tag: "扫街",
            lens: "首选：适马 30mm f/1.4（等效 45mm 黄金人文焦段，轻便锐利）；一镜走天下用 18-135",
            exposure: "A档 F2.0～F2.8 · 最低快门设 1/250s · ISO 自动(100-3200) · EV -0.3",
            whiteBalance: "AWB（氛围优先）或 5600K",
            focus: "AF-C + 跟踪:点M（开启人脸/人眼识别）",
            lookOrPP: "A7M5 用 FL / FL2；α6400 拍 RAW + App 套 FL2 / Classic Chrome",
            keyTips: [
                "连拍切到 Mid，遇到走动人物按住快门抓 2-3 张选表情最好的一张",
                "顺光用 F2.8 兼顾环境交代，逆光稍微减 0.3~0.7 EV 保留天空层次"
            ]
        ),
        ShootingSceneTip(
            id: "portrait-bokeh",
            title: "人像特写 / 奶油虚化",
            tag: "人像",
            lens: "首选：适马 56mm f/1.4（等效 85mm 人像镜皇，压缩感与虚化顶级）；半身带景用 30mm f/1.4",
            exposure: "A档 F1.4～F1.8 · 快门 ≥1/250s（防微抖）· ISO 自动(100-1600) · EV +0.3 提亮肤色",
            whiteBalance: "5200K～5600K（偏白皙通透）或 AWB 白色优先",
            focus: "AF-C + 广域/区 + 人眼实时对焦（开启）",
            lookOrPP: "A7M5 用 PT / FL3；α6400 暗房套 Portra 400 或 FL3 清透",
            keyTips: [
                "56mm 无防抖，安全快门尽量不低于 1/160s～1/250s",
                "逆光人像开「人脸优先多重测光」，避免人脸欠曝发灰"
            ]
        ),
        ShootingSceneTip(
            id: "night-neon",
            title: "夜景街头 / 霓虹人像与车流",
            tag: "夜景",
            lens: "首选：适马 30mm f/1.4 或 16mm f/1.4（大光圈吃光，α6400 压低 ISO 的关键）",
            exposure: "M/A档 F1.4～F1.8 · 快门 1/60s～1/125s · ISO 自动上限 6400（A7M5 可到 12800）· EV -0.7 压高光",
            whiteBalance: "3800K～4300K（清冷赛博青蓝感）或 4800K 保留暖霓虹",
            focus: "AF-S / AF-C 点对焦对在有光照的边缘或眼部",
            lookOrPP: "CineStill 800T（高光泛红青调绝配夜景）或 FL 经典胶片",
            keyTips: [
                "夜景切忌拉高曝光把黑夜拍成白天，宁欠勿过，高光灯牌不炸才有质感",
                "手持 1/60s 以下建议连拍 3 张挑最稳的一张"
            ]
        ),
        ShootingSceneTip(
            id: "travel-landscape",
            title: "旅行风光 / 蓝调时刻 / 远景特写",
            tag: "风光",
            lens: "大场景：适马 16mm f/1.4；一镜兼顾山峰/建筑局部压缩：索尼 18-135 OSS",
            exposure: "A档 F5.6～F8（最佳锐度）· ISO 100 · 有脚架用低速快门，手持保证 ≥1/125s",
            whiteBalance: "日光 5500K（日出日落手动 6200K 保留金黄暖调，勿用 AWB 洗白晚霞）",
            focus: "AF-S 单点对焦在画面中景 1/3 处（超焦距）",
            lookOrPP: "拍 ARW 留后期空间，直出可套 Fuji Provia / VV 鲜明",
            keyTips: [
                "18-135 记得打开镜头侧面的 OSS 防抖（上架时关闭 OSS）",
                "日落黄金时刻用 AWB 会自动抵消暖色，手动 6000K-6500K 氛围瞬间出来"
            ]
        ),
        ShootingSceneTip(
            id: "handheld-video",
            title: "手持拍视频 / Vlog 通用模板",
            tag: "视频",
            lens: "自拍/大环境：适马 16mm f/1.4；走拍兼顾特写且要防抖：索尼 18-135 OSS",
            exposure: "M档 4K 30p 配 1/60s（180° 快门法则）· F2.0～F4 · ISO 自动（S-Log3 基准 ISO 800）",
            whiteBalance: "必须手动固定色温（室外 5500K / 室内 4200K），防止镜头移动色温漂移",
            focus: "AF-C + 人脸优先，对焦速度设为「标准/慢」更有电影呼吸感",
            lookOrPP: "省事直出：PP 关闭 + FL2/FL3 监看；调色：PP8(S-Log3) + App 挂 S-Log 还原 LUT",
            keyTips: [
                "开启本 App 的「斑马纹」控肤色/天空高光，「峰值对焦」核对焦点",
                "α6400 4K30p 有轻微裁切，用 16mm 刚好等效约 28mm，构图很舒服"
            ]
        )
    ]
}

struct SceneShootingTipsSheet: View {
    @ObservedObject private var store = ShootingTipsStore.shared
    @State private var selectedTag: String = "全部"
    @State private var showAddSheet: Bool = false
    @State private var copiedBanner: String?
    let onDismiss: () -> Void

    private var tags: [String] {
        var set = ["全部"]
        for t in store.allTips where !set.contains(t.tag) {
            set.append(t.tag)
        }
        return set
    }

    private var filteredTips: [ShootingSceneTip] {
        selectedTag == "全部" ? store.allTips : store.allTips.filter { $0.tag == selectedTag }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    // Tag filter pills
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(tags, id: \.self) { tag in
                                let active = selectedTag == tag
                                Button {
                                    selectedTag = tag
                                } label: {
                                    Text(tag)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(active ? .black : .white.opacity(0.85))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(active ? AppleTheme.cameraGold : AppleTheme.studioChip)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }

                    if let msg = copiedBanner {
                        Text(msg)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(AppleTheme.cameraGold)
                    }

                    ForEach(filteredTips) { tip in
                        tipCard(tip)
                    }
                }
                .padding(.vertical, 10)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("场景镜头与参数速查")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showAddSheet = true
                    } label: {
                        Label("新增", systemImage: "plus")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { onDismiss() }
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddCustomTipSheet { newTip in
                    store.add(newTip)
                    showAddSheet = false
                } onCancel: {
                    showAddSheet = false
                }
                .preferredColorScheme(.dark)
            }
        }
    }

    private func tipCard(_ tip: ShootingSceneTip) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(tip.title)
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                Spacer()
                Text(tip.tag)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(AppleTheme.cameraGold)
                    .clipShape(Capsule())
            }

            tipRow(icon: "camera.aperture", label: "镜头", text: tip.lens)
            tipRow(icon: "dial.medium", label: "曝光", text: tip.exposure)
            tipRow(icon: "thermometer.sun", label: "色温", text: tip.whiteBalance)
            tipRow(icon: "viewfinder", label: "对焦", text: tip.focus)
            tipRow(icon: "cube.transparent", label: "风格", text: tip.lookOrPP)

            if !tip.keyTips.isEmpty {
                Divider().background(Color.white.opacity(0.12))
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(tip.keyTips, id: \.self) { item in
                        HStack(alignment: .top, spacing: 6) {
                            Text("•").foregroundStyle(AppleTheme.cameraGold)
                            Text(item)
                                .font(.caption)
                                .foregroundStyle(.white.opacity(0.82))
                        }
                    }
                }
            }

            HStack {
                Spacer()
                if tip.isCustom {
                    Button("删除", role: .destructive) {
                        store.delete(tip)
                    }
                    .font(.caption)
                }
                Button("复制要点") {
                    UIPasteboard.general.string = """
                    【\(tip.title)】
                    镜头：\(tip.lens)
                    曝光：\(tip.exposure)
                    色温：\(tip.whiteBalance)
                    对焦：\(tip.focus)
                    风格：\(tip.lookOrPP)
                    """
                    copiedBanner = "已复制「\(tip.title)」参数要点"
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AppleTheme.cameraGold)
            }
        }
        .padding(14)
        .background(Color(white: 0.11))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(Color.white.opacity(0.08), lineWidth: 0.5)
        )
        .padding(.horizontal, 14)
    }

    private func tipRow(icon: String, label: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(AppleTheme.cameraGold)
                .frame(width: 16, alignment: .center)
                .padding(.top, 2)
            Text("\(label)：")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.65))
            Text(text)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.92))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct AddCustomTipSheet: View {
    @State private var title = ""
    @State private var tag = "自定义"
    @State private var lens = ""
    @State private var exposure = ""
    @State private var wb = ""
    @State private var focus = ""
    @State private var look = ""
    @State private var note = ""

    let onSave: (ShootingSceneTip) -> Void
    let onCancel: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("场景信息") {
                    TextField("场景名称（如：海边日落人像）", text: $title)
                    TextField("分类标签", text: $tag)
                }
                Section("核心参数") {
                    TextField("推荐镜头（如：适马 56mm f/1.4）", text: $lens)
                    TextField("光圈 / 快门 / ISO / EV", text: $exposure)
                    TextField("色温（如：5500K）", text: $wb)
                    TextField("对焦（如：AF-C 人眼）", text: $focus)
                    TextField("PP / 滤镜（如：FL2）", text: $look)
                    TextField("避坑备忘（可选）", text: $note)
                }
            }
            .navigationTitle("新增自定义场景")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let tip = ShootingSceneTip(
                            id: UUID().uuidString,
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            tag: tag.isEmpty ? "自定义" : tag,
                            lens: lens.isEmpty ? "--" : lens,
                            exposure: exposure.isEmpty ? "--" : exposure,
                            whiteBalance: wb.isEmpty ? "AWB" : wb,
                            focus: focus.isEmpty ? "AF-C" : focus,
                            lookOrPP: look.isEmpty ? "标准" : look,
                            keyTips: note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [note],
                            isCustom: true
                        )
                        onSave(tip)
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
#endif
