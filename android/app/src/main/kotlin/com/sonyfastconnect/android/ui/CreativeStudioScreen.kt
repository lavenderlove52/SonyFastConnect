package com.sonyfastconnect.android.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.sonyfastconnect.android.creative.CollageBackground
import com.sonyfastconnect.android.creative.CollageLayout
import com.sonyfastconnect.android.creative.CreativeStudioViewModel
import com.sonyfastconnect.android.creative.CreativeSubTab
import com.sonyfastconnect.android.creative.CreativeUiState
import com.sonyfastconnect.android.gallery.ExportBorderStyle
import com.sonyfastconnect.android.gallery.ExportWatermarkConfig
import com.sonyfastconnect.android.monitor.BuiltInFilmLook
import com.sonyfastconnect.android.monitor.SavedCubeLut

private val StudioGold = Color(0xFFFFD166)
private val StudioCard = Color(0xFF151518)
private val StudioChip = Color(0xFF232328)

@Composable
fun CreativeStudioScreen(
    viewModel: CreativeStudioViewModel,
    savedLuts: List<SavedCubeLut>
) {
    val state by viewModel.uiState.collectAsState()

    val singlePhotoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) viewModel.loadEditPhoto(uri)
    }
    val multiPhotoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetMultipleContents()) { uris: List<Uri> ->
        if (uris.isNotEmpty()) viewModel.loadCollagePhotos(uris)
    }
    val videoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) viewModel.loadVideo(uri)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .padding(horizontal = 10.dp, vertical = 6.dp)
    ) {
        // Sub-tab switcher: 调色暗房 | 拼图 | 视频转动图
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(StudioCard, RoundedCornerShape(10.dp))
                .padding(4.dp),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            CreativeSubTab.entries.forEach { tab ->
                val active = state.activeSubTab == tab
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .clip(RoundedCornerShape(8.dp))
                        .background(if (active) StudioGold else Color.Transparent)
                        .clickable { viewModel.selectSubTab(tab) }
                        .padding(vertical = 7.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = tab.label,
                        color = if (active) Color.Black else Color.White.copy(alpha = 0.8f),
                        fontSize = 12.sp,
                        fontWeight = if (active) FontWeight.Bold else FontWeight.Medium
                    )
                }
            }
        }

        // Status banner + progress bar
        Spacer(Modifier.height(6.dp))
        Text(
            text = state.statusMessage,
            color = Color.White.copy(alpha = 0.72f),
            fontSize = 11.sp,
            maxLines = 1,
            modifier = Modifier.padding(horizontal = 4.dp)
        )
        if (state.isBusy) {
            Spacer(Modifier.height(4.dp))
            if (state.progress > 0f && state.progress < 1f) {
                LinearProgressIndicator(
                    progress = { state.progress },
                    color = StudioGold,
                    trackColor = StudioChip,
                    modifier = Modifier.fillMaxWidth()
                )
            } else {
                LinearProgressIndicator(
                    color = StudioGold,
                    trackColor = StudioChip,
                    modifier = Modifier.fillMaxWidth()
                )
            }
        }
        Spacer(Modifier.height(6.dp))

        Box(modifier = Modifier.weight(1f)) {
            when (state.activeSubTab) {
                CreativeSubTab.COLOR_DARKROOM -> ColorDarkroomPane(
                    state = state,
                    savedLuts = savedLuts,
                    viewModel = viewModel,
                    onPickPhoto = { singlePhotoPicker.launch("image/*") }
                )
                CreativeSubTab.COLLAGE -> CollagePane(
                    state = state,
                    viewModel = viewModel,
                    onPickPhotos = { multiPhotoPicker.launch("image/*") }
                )
                CreativeSubTab.VIDEO_GIF -> VideoToGifPane(
                    state = state,
                    viewModel = viewModel,
                    onPickVideo = { videoPicker.launch("video/*") }
                )
            }
        }
    }
}

@Composable
private fun ColorDarkroomPane(
    state: CreativeUiState,
    savedLuts: List<SavedCubeLut>,
    viewModel: CreativeStudioViewModel,
    onPickPhoto: () -> Unit
) {
    var showWatermarkDialog by remember { mutableStateOf(false) }

    if (showWatermarkDialog) {
        CreativeWatermarkDialog(
            initial = state.watermarkConfig,
            onSave = {
                viewModel.updateWatermarkConfig(it)
                showWatermarkDialog = false
            },
            onDismiss = { showWatermarkDialog = false }
        )
    }

    Column(modifier = Modifier.fillMaxSize()) {
        // Preview canvas
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard),
            contentAlignment = Alignment.Center
        ) {
            val preview = if (state.showOriginalCompare) state.editOriginalPreview else state.editGradedPreview
            if (preview != null) {
                Image(
                    bitmap = preview.asImageBitmap(),
                    contentDescription = "调色预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                )
                // Top-right quick actions
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                ) {
                    StudioPill(
                        label = if (state.showOriginalCompare) "原图" else "对比原图",
                        active = state.showOriginalCompare,
                        onClick = { viewModel.toggleCompareOriginal() }
                    )
                    StudioPill(
                        label = if (state.watermarkConfig.isActive) "边框✓" else "边框/水印",
                        active = state.watermarkConfig.isActive,
                        onClick = { showWatermarkDialog = true }
                    )
                    StudioPill(label = "换图", active = false, onClick = onPickPhoto)
                }
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("暗房调色 & 胶片 LUT", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("支持曝光/高光阴影/色温/暗角颗粒 + 13 款胶片与边框水印", color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = onPickPhoto,
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) {
                        Text("从手机相册选择照片", fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }

        if (state.editUri != null) {
            Spacer(Modifier.height(8.dp))
            // Film & Custom LUT strip
            LazyRow(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                contentPadding = PaddingValues(horizontal = 2.dp)
            ) {
                items(BuiltInFilmLook.entries) { look ->
                    val active = state.selectedLookLabel == look.label
                    StudioPill(
                        label = look.label,
                        active = active,
                        onClick = { viewModel.selectBuiltInEditLook(look) }
                    )
                }
                items(savedLuts, key = { it.id }) { saved ->
                    val active = state.selectedLookLabel == "LUT: ${saved.name}"
                    StudioPill(
                        label = saved.name,
                        active = active,
                        onClick = { viewModel.selectSavedEditLut(saved) }
                    )
                }
            }

            Spacer(Modifier.height(6.dp))

            // Scrollable sliders panel
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(210.dp)
                    .background(StudioCard, RoundedCornerShape(10.dp))
                    .verticalScroll(rememberScrollState())
                    .padding(horizontal = 12.dp, vertical = 8.dp)
            ) {
                val adj = state.adjustments
                if (state.selectedLookLabel != BuiltInFilmLook.NONE.label) {
                    StudioSliderRow("LUT 强度", "${(adj.lutStrength * 100).toInt()}%", adj.lutStrength, 0f..1f) { v ->
                        viewModel.updateAdjustments { it.copy(lutStrength = v) }
                    }
                }
                StudioSliderRow("曝光", String.format("%+.2f EV", adj.exposure), adj.exposure, -2f..2f) { v ->
                    viewModel.updateAdjustments { it.copy(exposure = v) }
                }
                StudioSliderRow("对比度", "${adj.contrast.toInt()}", adj.contrast, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(contrast = v) }
                }
                StudioSliderRow("高光", "${adj.highlights.toInt()}", adj.highlights, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(highlights = v) }
                }
                StudioSliderRow("阴影", "${adj.shadows.toInt()}", adj.shadows, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(shadows = v) }
                }
                StudioSliderRow("色温", "${adj.warmth.toInt()}", adj.warmth, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(warmth = v) }
                }
                StudioSliderRow("色调", "${adj.tint.toInt()}", adj.tint, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(tint = v) }
                }
                StudioSliderRow("饱和度", "${adj.saturation.toInt()}", adj.saturation, -100f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(saturation = v) }
                }
                StudioSliderRow("暗角", "${adj.vignette.toInt()}", adj.vignette, 0f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(vignette = v) }
                }
                StudioSliderRow("胶片颗粒", "${adj.grain.toInt()}", adj.grain, 0f..100f) { v ->
                    viewModel.updateAdjustments { it.copy(grain = v) }
                }
            }

            Spacer(Modifier.height(8.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { viewModel.resetAdjustments() },
                    colors = ButtonDefaults.buttonColors(containerColor = StudioChip, contentColor = Color.White),
                    modifier = Modifier.weight(0.35f)
                ) {
                    Text("重置")
                }
                Button(
                    onClick = { viewModel.exportEditedPhoto() },
                    enabled = !state.isBusy,
                    colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                    modifier = Modifier.weight(0.65f)
                ) {
                    Text("导出高清照片到相册", fontWeight = FontWeight.Bold)
                }
            }
        }
    }
}

@Composable
private fun CollagePane(
    state: CreativeUiState,
    viewModel: CreativeStudioViewModel,
    onPickPhotos: () -> Unit
) {
    val cfg = state.collageConfig
    Column(modifier = Modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard),
            contentAlignment = Alignment.Center
        ) {
            val preview = state.collagePreview
            if (preview != null) {
                Image(
                    bitmap = preview.asImageBitmap(),
                    contentDescription = "拼图预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                )
                StudioPill(
                    label = "重选照片 (${state.collageUris.size})",
                    active = false,
                    onClick = onPickPhotos,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                )
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("多图电影长图 & 网格拼图", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("支持 2～9 张照片，竖拼长图/横拼/九宫格与底部签名", color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = onPickPhotos,
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) {
                        Text("选择 2～9 张照片", fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }

        if (state.collageUris.isNotEmpty()) {
            Spacer(Modifier.height(8.dp))
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(StudioCard, RoundedCornerShape(10.dp))
                    .padding(10.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(CollageLayout.entries) { layout ->
                        StudioPill(
                            label = layout.label,
                            active = cfg.layout == layout,
                            onClick = { viewModel.updateCollageConfig { it.copy(layout = layout) } }
                        )
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("底色", color = Color.White.copy(alpha = 0.7f), fontSize = 11.sp)
                    CollageBackground.entries.forEach { bg ->
                        StudioPill(
                            label = bg.label,
                            active = cfg.background == bg,
                            onClick = { viewModel.updateCollageConfig { it.copy(background = bg) } }
                        )
                    }
                }
                StudioSliderRow("留白间距", "${cfg.spacingPx}px", cfg.spacingPx.toFloat(), 0f..50f) { v ->
                    viewModel.updateCollageConfig { it.copy(spacingPx = v.toInt()) }
                }
                StudioSliderRow("图片圆角", "${cfg.cornerRadiusPx.toInt()}px", cfg.cornerRadiusPx, 0f..40f) { v ->
                    viewModel.updateCollageConfig { it.copy(cornerRadiusPx = v) }
                }
                OutlinedTextField(
                    value = cfg.footerText,
                    onValueChange = { txt -> viewModel.updateCollageConfig { it.copy(footerText = txt) } },
                    label = { Text("底部签名水印（可选）", fontSize = 11.sp) },
                    singleLine = true,
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedTextColor = Color.White,
                        unfocusedTextColor = Color.White,
                        focusedBorderColor = StudioGold,
                        unfocusedBorderColor = Color.White.copy(alpha = 0.35f),
                        focusedLabelColor = StudioGold,
                        unfocusedLabelColor = Color.White.copy(alpha = 0.65f),
                        cursorColor = StudioGold
                    ),
                    modifier = Modifier.fillMaxWidth()
                )
            }
            Spacer(Modifier.height(8.dp))
            Button(
                onClick = { viewModel.exportCollage() },
                enabled = !state.isBusy,
                colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                modifier = Modifier.fillMaxWidth()
            ) {
                Text("导出高清拼图到相册", fontWeight = FontWeight.Bold)
            }
        }
    }
}

@Composable
private fun VideoToGifPane(
    state: CreativeUiState,
    viewModel: CreativeStudioViewModel,
    onPickVideo: () -> Unit
) {
    Column(modifier = Modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard),
            contentAlignment = Alignment.Center
        ) {
            val preview = state.videoPreviewFrame
            if (preview != null) {
                Image(
                    bitmap = preview.asImageBitmap(),
                    contentDescription = "视频帧预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                )
                StudioPill(
                    label = "换视频",
                    active = false,
                    onClick = onPickVideo,
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                )
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("视频转 GIF 动图 & 高清抽帧", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("可截取片段、叠加 FL/胶片风格、自定义帧率与宽度", color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = onPickVideo,
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) {
                        Text("从手机相册选择视频", fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }

        if (state.videoUri != null) {
            Spacer(Modifier.height(8.dp))
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(StudioCard, RoundedCornerShape(10.dp))
                    .padding(10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                val maxStart = (state.videoDurationMs - 500L).coerceAtLeast(1000L).toFloat()
                StudioSliderRow(
                    label = "起点时间",
                    valueText = String.format("%.1fs", state.videoStartMs / 1000f),
                    value = state.videoStartMs.toFloat().coerceIn(0f, maxStart),
                    range = 0f..maxStart
                ) { v -> viewModel.updateVideoStartMs(v.toLong()) }

                StudioSliderRow(
                    label = "动图时长",
                    valueText = String.format("%.1fs", state.videoClipDurationMs / 1000f),
                    value = state.videoClipDurationMs.toFloat(),
                    range = 1000f..6000f
                ) { v -> viewModel.updateVideoClipDurationMs(v.toLong()) }

                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("帧率", color = Color.White.copy(alpha = 0.7f), fontSize = 11.sp)
                    listOf(6, 8, 10, 12, 15).forEach { fps ->
                        StudioPill("${fps}fps", state.gifFps == fps) { viewModel.updateGifFps(fps) }
                    }
                }
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("宽度", color = Color.White.copy(alpha = 0.7f), fontSize = 11.sp)
                    listOf(360, 480, 640).forEach { w ->
                        StudioPill("${w}px", state.gifWidth == w) { viewModel.updateGifWidth(w) }
                    }
                }
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(BuiltInFilmLook.entries) { look ->
                        StudioPill(look.label, state.gifLook == look) { viewModel.updateGifLook(look) }
                    }
                }
            }

            Spacer(Modifier.height(8.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { viewModel.exportCurrentVideoFrame() },
                    enabled = !state.isBusy,
                    colors = ButtonDefaults.buttonColors(containerColor = StudioChip, contentColor = Color.White),
                    modifier = Modifier.weight(0.42f)
                ) {
                    Text("当前帧存图")
                }
                Button(
                    onClick = { viewModel.exportGif() },
                    enabled = !state.isBusy,
                    colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                    modifier = Modifier.weight(0.58f)
                ) {
                    Text("导出 GIF 动图到相册", fontWeight = FontWeight.Bold)
                }
            }
        }
    }
}

@Composable
private fun StudioSliderRow(
    label: String,
    valueText: String,
    value: Float,
    range: ClosedFloatingPointRange<Float>,
    onValueChange: (Float) -> Unit
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(
            text = label,
            color = Color.White.copy(alpha = 0.85f),
            fontSize = 11.sp,
            modifier = Modifier.width(56.dp)
        )
        Slider(
            value = value.coerceIn(range.start, range.endInclusive),
            onValueChange = onValueChange,
            valueRange = range,
            colors = SliderDefaults.colors(
                thumbColor = StudioGold,
                activeTrackColor = StudioGold,
                inactiveTrackColor = StudioChip
            ),
            modifier = Modifier
                .weight(1f)
                .height(32.dp)
        )
        Text(
            text = valueText,
            color = StudioGold,
            fontSize = 11.sp,
            fontFamily = FontFamily.Monospace,
            modifier = Modifier.width(58.dp)
        )
    }
}

@Composable
private fun StudioPill(
    label: String,
    active: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    Box(
        modifier = modifier
            .clip(RoundedCornerShape(14.dp))
            .background(if (active) StudioGold else StudioChip)
            .border(1.dp, if (active) StudioGold else Color.White.copy(alpha = 0.14f), RoundedCornerShape(14.dp))
            .clickable(onClick = onClick)
            .padding(horizontal = 10.dp, vertical = 5.dp)
    ) {
        Text(
            text = label,
            color = if (active) Color.Black else Color.White,
            fontSize = 11.sp,
            fontWeight = if (active) FontWeight.Bold else FontWeight.Medium
        )
    }
}

@Composable
private fun CreativeWatermarkDialog(
    initial: ExportWatermarkConfig,
    onSave: (ExportWatermarkConfig) -> Unit,
    onDismiss: () -> Unit
) {
    var style by remember { mutableStateOf(initial.borderStyle) }
    var customText by remember { mutableStateOf(initial.customText) }
    var showModel by remember { mutableStateOf(initial.showCameraModel) }
    var showDate by remember { mutableStateOf(initial.showDate) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("导出边框与水印") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(ExportBorderStyle.entries) { item ->
                        StudioPill(item.label, style == item) { style = item }
                    }
                }
                OutlinedTextField(
                    value = customText,
                    onValueChange = { customText = it },
                    label = { Text("自定义签名（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("显示机型标签", fontSize = 13.sp)
                    Switch(checked = showModel, onCheckedChange = { showModel = it })
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("显示日期", fontSize = 13.sp)
                    Switch(checked = showDate, onCheckedChange = { showDate = it })
                }
            }
        },
        confirmButton = {
            TextButton(onClick = {
                onSave(ExportWatermarkConfig(style, customText, showModel, showDate))
            }) { Text("应用", fontWeight = FontWeight.Bold) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("取消") }
        }
    )
}
