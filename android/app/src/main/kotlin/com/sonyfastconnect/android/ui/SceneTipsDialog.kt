package com.sonyfastconnect.android.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp

data class AndroidSceneTip(
    val title: String,
    val tag: String,
    val lens: String,
    val exposure: String,
    val wb: String,
    val focus: String,
    val look: String,
    val notes: List<String>
)

private val BuiltInAndroidSceneTips = listOf(
    AndroidSceneTip(
        title = "α6400 · PP10 (HLG2) 黄金参数配方",
        tag = "PP10",
        lens = "18-135 OSS（白天/行车）与适马 16mm f/1.4（夜景/弱光）通用",
        exposure = "原生最低 ISO 125（夜景自动 ISO 上限 3200/6400）· 曝光补偿 EV +0.3～+0.7（向右微曝暗部更干净）",
        wb = "手动定 K 值最稳：晴天/黄昏 5500K · 阴天 6000K · 夜晚霓虹 4200K–4500K（忌 AWB）",
        focus = "行车用 AF-S 对车外合焦后切 MF 锁死；手持 Vlog 用 AF-C + 人脸优先",
        look = "菜单 拍摄设置1 → 图片配置文件 → PP10 → 按右键：伽玛 HLG2 · 色彩模式改 709（关键！）· 黑电平 0(-2) · 饱和度 0(+3) · 细节 -5",
        notes = listOf(
            "色彩模式务必把默认 BT.2020 改成 709：导进手机/剪映不偏绿发灰，套普通 LUT 色彩准确",
            "斑马纹设为 100+（或 95+）：窗外天空刚出现轻微斑马纹时高光刚好不过曝",
            "菜单 设置 → 伽玛显示辅助 → 开 自动，屏幕预览即恢复正常对比度"
        )
    ),
    AndroidSceneTip(
        title = "4K 25p vs 1080p 码率与 128G 录制时长",
        tag = "码率/1080",
        lens = "4K 25p 画质最锐；车内颠簸压果冻或拍慢动作切 1080p 50p/100p",
        exposure = "4K 25p→快门 1/50s · 1080p 50p→快门 1/100s · 1080p 100p(4×慢动作)→快门 1/200s",
        wb = "按场景手动固定 K 值（同组镜头保持同一色温方便剪辑）",
        focus = "1080p 50p/100p 跟踪追焦比 4K 更顺滑，几乎无果冻效应",
        look = "同样套用 PP10 (HLG2 + 709) 或直出标准",
        notes = listOf(
            "4K 25p 100M（车拍首选，需 U3/V30 卡）：128G 可录约 2h35m（~45GB/h），高速树影暗部不糊",
            "4K 25p 60M（U1 卡或长途备选）：128G 可录约 4h20m（~27GB/h）",
            "1080p 50p 50M（颠簸车拍/丝滑2×慢放）：128G 可录约 5h10m（~22GB/h），强烈推荐压果冻",
            "1080p 25p 50M（超长连录省空间）：128G 可录约 5h10m，快门 1/50s",
            "1080p 100p 100M（4× 电影慢动作）：128G 可录约 2h35m，快门 1/200s（注意此模式无录音）"
        )
    ),
    AndroidSceneTip(
        title = "索尼 18-135mm F3.5-5.6 OSS 专属设置",
        tag = "18-135",
        lens = "焦段全能 + 内置 OSS 光学防抖，白天车拍、旅拍、走拍视频绝对主力",
        exposure = "视频：4K 25p 用 1/50s · 1080p 50p 用 1/100s · F5.6～F8；照片：A档 F5.6～F8 · 广角≥1/125s / 长焦135mm≥1/320s",
        wb = "室外晴天 5500K / 阴天 6000K；拍照可用 AWB",
        focus = "视频走拍/扫街用 AF-C；车拍透过玻璃先 AF-S 对车外合焦再切 MF 锁焦",
        look = "视频用 PP10 (HLG2 + 709)；照片用 RAW 或 FL2/Classic Chrome",
        notes = listOf(
            "OSS 开关在机身菜单（镜头侧面无物理开关）：MENU → 拍摄设置2 → SteadyShot → 开",
            "取景器显示「手掌+波纹」且无 OFF 斜杠即防抖已生效；上三脚架拍静止画面时记得关掉",
            "白天车拍优先拧在 18mm 端（视角广、抖动最不明显）；夜晚/隧道光圈偏小，果断换适马 16mm"
        )
    ),
    AndroidSceneTip(
        title = "适马 16mm F1.4 DC DN 专属设置",
        tag = "适马16",
        lens = "无防抖！但 F1.4 大光圈进光量比 18-135 大 3 档以上，夜景/车内暗光/大景王者",
        exposure = "夜晚视频：F1.4～F2.0 · 1/50s(4K25p)或1/100s(1080p50p) · ISO自动(上限3200-6400)；白天没ND收 F5.6～F8",
        wb = "夜景街景 4200K–4500K（高级冷调）或 4800K；晴天风光 5500K",
        focus = "F1.4 景深极浅：拍人开 AF-C + 人眼对焦；拍风景/车外夜景切 MF 对焦无限远前一点",
        look = "夜景视频 PP10 (HLG2 + 709)；夜景照片 EV -0.7 压灯牌配 CineStill 800T",
        notes = listOf(
            "装此镜头时菜单 SteadyShot 会自动变灰（镜头与 α6400 均无防抖），拍视频务必架支架或双手夹紧",
            "车内夜拍切 1080p 50p (1/100s) 可减轻手持微抖与果冻，后期降速到 25p 更稳",
            "白天想保留 F1.4～F2.0 虚化拍视频，需加 ND8/ND16 滤镜，否则 1/50s 必然过曝"
        )
    ),
    AndroidSceneTip(
        title = "车内后排架机拍前方风景（行车 POV）",
        tag = "车拍",
        lens = "白天首选 18-135 OSS 拧 18mm（开机身 SteadyShot 防抖）；夜晚/隧道暗光换适马 16mm f/1.4",
        exposure = "4K 25p 100M 配 1/50s（或 1080p 50p 50M 配 1/100s 压果冻）· F5.6～F8 · PP10 下 EV +0.3～+0.7",
        wb = "手动固定 5500K（晴）/ 6000K（阴）/ 4300K（夜），忌 AWB（进出树荫隧道会跳色）",
        focus = "先用 AF-S 透过玻璃对车外 3～5m 路面/路牌合焦，立刻切 MF 锁死（勿对焦玻璃，忌广域 AF-C）",
        look = "α6400 首选 PP10（HLG2 + 色彩模式 709，细节 -5，原生 ISO 125）；完全不后期选标准直出",
        notes = listOf(
            "手持别把机身或手肘硬顶在车窗/门板上，车身共振会直接产生明显果冻抖动",
            "路面颠簸 4K 25p 果冻明显时，果断切 1080p 50p 50M + 1/100s，稳非常多",
            "晴天 1/50s 易过曝建议加 ND8/ND16，压前挡风玻璃反光可加 CPL 偏振镜"
        )
    ),
    AndroidSceneTip(
        title = "白天扫街 / 人文抓拍",
        tag = "扫街",
        lens = "首选适马 30mm f/1.4（等效 45mm）；一镜走天下用 18-135",
        exposure = "A档 F2.0～F2.8 · 最低快门 1/250s · ISO自动(100-3200) · EV -0.3",
        wb = "AWB 或 5600K",
        focus = "AF-C + 跟踪:点M（开启人眼识别）",
        look = "FL2 暖胶片 / Classic Chrome",
        notes = listOf("连拍切 Mid 抓步态，逆光适当 -0.3~-0.7 EV")
    ),
    AndroidSceneTip(
        title = "人像特写 / 奶油虚化",
        tag = "人像",
        lens = "首选适马 56mm f/1.4（等效 85mm）；半身带景用 30mm f/1.4",
        exposure = "A档 F1.4～F1.8 · 快门 ≥1/250s · ISO自动 · EV +0.3",
        wb = "5200K～5600K",
        focus = "AF-C + 广域/区 + 人眼对焦",
        look = "Portra 400 / FL3 清透",
        notes = listOf("56mm 无防抖，快门尽量 ≥1/200s；逆光开人脸优先测光")
    ),
    AndroidSceneTip(
        title = "夜景街头 / 霓虹车流",
        tag = "夜景",
        lens = "适马 30mm f/1.4 或 16mm f/1.4",
        exposure = "F1.4～F1.8 · 1/60s～1/125s · ISO上限6400 · EV -0.7 压灯牌高光",
        wb = "3800K～4300K（清冷青蓝）或 4800K",
        focus = "AF-S / AF-C 点对焦在有光照的边缘",
        look = "CineStill 800T / FL 胶片",
        notes = listOf("夜景宁欠勿过，灯牌不炸才有高级感")
    ),
    AndroidSceneTip(
        title = "旅行风光 / 蓝调时刻",
        tag = "风光",
        lens = "大场景 16mm f/1.4；局部压缩 18-135 OSS",
        exposure = "A档 F5.6～F8 · ISO 100 · 手持 ≥1/125s",
        wb = "日光 5500K（日落手动 6200K 留金黄暖调，忌 AWB）",
        focus = "AF-S 单点对焦中景 1/3 处",
        look = "拍 RAW，直出可套 Fuji Provia",
        notes = listOf("18-135 手持开 OSS，上架关 OSS")
    ),
    AndroidSceneTip(
        title = "手持拍视频 / Vlog",
        tag = "视频",
        lens = "自拍/大环境 16mm f/1.4；走拍防抖 18-135 OSS",
        exposure = "M档 4K30p 配 1/60s · F2.0～F4 · ISO自动",
        wb = "手动固定色温（室外 5500K / 室内 4200K）",
        focus = "AF-C + 人脸优先",
        look = "PP 关闭 + FL2/FL3 监看；后期选 PP8(S-Log3)",
        notes = listOf("开斑马纹控高光，开峰值对焦核对焦点")
    )
)

@Composable
fun SceneTipsDialog(onDismiss: () -> Unit) {
    val tags = remember { listOf("全部") + BuiltInAndroidSceneTips.map { it.tag }.distinct() }
    var selectedTag by remember { mutableStateOf("全部") }
    val filtered = remember(selectedTag) {
        if (selectedTag == "全部") BuiltInAndroidSceneTips else BuiltInAndroidSceneTips.filter { it.tag == selectedTag }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("场景镜头与参数速查", fontSize = 16.sp, fontWeight = FontWeight.Bold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(tags) { tag ->
                        val active = selectedTag == tag
                        Surface(
                            color = if (active) Color(0xFFFFD166) else Color(0xFF2A2A2E),
                            shape = RoundedCornerShape(12.dp),
                            modifier = Modifier.clickable { selectedTag = tag }
                        ) {
                            Text(
                                text = tag,
                                color = if (active) Color.Black else Color.White,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                            )
                        }
                    }
                }
                LazyColumn(
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 400.dp)
                ) {
                    items(filtered) { tip ->
                        Column(
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(Color(0xFF1A1A1E), RoundedCornerShape(10.dp))
                                .padding(10.dp)
                        ) {
                            Row(modifier = Modifier.fillMaxWidth()) {
                                Text(tip.title, color = Color(0xFFFFD166), fontSize = 13.sp, fontWeight = FontWeight.Bold)
                                Spacer(Modifier.weight(1f))
                            }
                            Text("镜头：${tip.lens}", color = Color.White, fontSize = 11.sp)
                            Text("曝光：${tip.exposure}", color = Color.White.copy(alpha = 0.9f), fontSize = 11.sp)
                            Text("色温：${tip.wb}", color = Color.White.copy(alpha = 0.9f), fontSize = 11.sp)
                            Text("对焦：${tip.focus}", color = Color.White.copy(alpha = 0.9f), fontSize = 11.sp)
                            Text("风格：${tip.look}", color = Color.White.copy(alpha = 0.85f), fontSize = 11.sp)
                            for (n in tip.notes) {
                                Text("• $n", color = Color.White.copy(alpha = 0.72f), fontSize = 11.sp)
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text("知道了") }
        }
    )
}
