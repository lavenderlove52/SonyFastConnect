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
        title = "车内后排架机拍前方风景（行车 POV）",
        tag = "车拍",
        lens = "白天首选索尼 18-135 OSS 拧 18mm（开 OSS 防抖压震动、更轻且可微调构图）；夜晚/隧道暗光换适马 16mm f/1.4",
        exposure = "视频：F5.6～F8 · 1/60s(30p)或1/120s(60p) · ISO自动 · EV -0.3～-0.7 保窗外高光；照片：F5.6～F8 · ≥1/500s",
        wb = "手动固定 5500K（晴）/ 6000K（阴），忌 AWB（进出树荫隧道会跳色）",
        focus = "先用 AF-S 透过玻璃对车外 3～5m 路面/路牌合焦，立刻切 MF 锁死（勿对焦玻璃，忌广域 AF-C）",
        look = "α6400 首选 PP10（HLG2 + 色彩模式 709，原生 ISO 125，8-bit 不易断层）；A7M5 可用 PP8(S-Log3)；完全不后期才选标准直出",
        notes = listOf(
            "α6400 无机身防抖：18-135 务必开 OSS；若 4K 果冻抖动明显果断切 1080p 50p/60p",
            "PP10 细节(Detail)建议设为 -5～-7，减少柏油路与车漆数码锐化",
            "晴天 1/60s 易过曝建议加 ND8/ND16，压玻璃反光可加 CPL 偏振镜"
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
