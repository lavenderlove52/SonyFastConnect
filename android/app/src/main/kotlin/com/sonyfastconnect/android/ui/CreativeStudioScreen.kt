package com.sonyfastconnect.android.ui

import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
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
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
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
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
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
import com.sonyfastconnect.android.creative.LiveBorderStyle
import com.sonyfastconnect.android.creative.LiveLayoutMode
import com.sonyfastconnect.android.creative.PhotoOverlayRenderer
import com.sonyfastconnect.android.creative.PhotoTextDirection
import com.sonyfastconnect.android.creative.PhotoTextFontStyle
import com.sonyfastconnect.android.creative.PhotoTextSwatch
import com.sonyfastconnect.android.gallery.ExportBorderStyle
import com.sonyfastconnect.android.gallery.ExportWatermarkConfig
import com.sonyfastconnect.android.monitor.BuiltInFilmLook
import com.sonyfastconnect.android.monitor.SavedCubeLut
import kotlinx.coroutines.delay
import kotlin.math.roundToInt

private val StudioGold = Color(0xFFFFD166)
private val StudioCard = Color(0xFF151518)
private val StudioChip = Color(0xFF232328)

@Composable
fun CreativeStudioScreen(
    viewModel: CreativeStudioViewModel,
    savedLuts: List<SavedCubeLut>
) {
    val state by viewModel.uiState.collectAsState()
    var pendingLiveSlotIndex by remember { mutableIntStateOf(0) }

    val singlePhotoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) viewModel.loadEditPhoto(uri)
    }
    val multiPhotoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetMultipleContents()) { uris: List<Uri> ->
        if (uris.isNotEmpty()) viewModel.loadCollagePhotos(uris)
    }
    val gifVideoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) viewModel.loadVideo(uri)
    }
    val liveVideoPicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri: Uri? ->
        if (uri != null) viewModel.loadLiveVideo(pendingLiveSlotIndex, uri)
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
            .padding(horizontal = 10.dp, vertical = 6.dp)
    ) {
        // 4 Sub-tabs: 调色/文字 | Live实况 | 拼图 | GIF动图
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(StudioCard, RoundedCornerShape(10.dp))
                .padding(4.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp)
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
                        fontSize = 11.sp,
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
                CreativeSubTab.LIVE_PHOTO -> LivePhotoPane(
                    state = state,
                    viewModel = viewModel,
                    onPickVideoForSlot = { slotIdx ->
                        pendingLiveSlotIndex = slotIdx
                        liveVideoPicker.launch("video/*")
                    }
                )
                CreativeSubTab.COLLAGE -> CollagePane(
                    state = state,
                    viewModel = viewModel,
                    onPickPhotos = { multiPhotoPicker.launch("image/*") }
                )
                CreativeSubTab.VIDEO_GIF -> VideoToGifPane(
                    state = state,
                    viewModel = viewModel,
                    onPickVideo = { gifVideoPicker.launch("video/*") }
                )
            }
        }
    }
}

// ==================== 1. COLOR DARKROOM + TEXT/EMOJI + PINCH ZOOM ====================

@Composable
private fun ColorDarkroomPane(
    state: CreativeUiState,
    savedLuts: List<SavedCubeLut>,
    viewModel: CreativeStudioViewModel,
    onPickPhoto: () -> Unit
) {
    var showWatermarkDialog by remember { mutableStateOf(false) }
    var editorMode by remember { mutableIntStateOf(0) } // 0 = 调色, 1 = 文字/贴纸
    var textDraft by remember { mutableStateOf("") }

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

    val selectedOverlay = state.overlays.firstOrNull { it.id == state.selectedOverlayId }

    Column(modifier = Modifier.fillMaxSize()) {
        // Preview canvas with pinch-to-zoom, drag-pan (or drag selected text in text mode), and double-tap zoom
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard)
                .pointerInput(state.editUri, editorMode, state.selectedOverlayId) {
                    if (state.editUri == null) return@pointerInput
                    detectTransformGestures { _, pan, zoom, _ ->
                        val draggingText = editorMode == 1 && state.selectedOverlayId != null && zoom == 1f
                        if (draggingText && pan != Offset.Zero) {
                            val w = size.width.toFloat().coerceAtLeast(1f)
                            val h = size.height.toFloat().coerceAtLeast(1f)
                            viewModel.updateSelectedOverlay { item ->
                                item.copy(
                                    normX = (item.normX + pan.x / (w * state.editZoom)).coerceIn(0.05f, 0.95f),
                                    normY = (item.normY + pan.y / (h * state.editZoom)).coerceIn(0.05f, 0.95f)
                                )
                            }
                        } else if (zoom != 1f || pan != Offset.Zero) {
                            viewModel.applyEditZoomAndPan(
                                zoomChange = zoom,
                                panDx = pan.x,
                                panDy = pan.y,
                                containerW = size.width.toFloat(),
                                containerH = size.height.toFloat()
                            )
                        }
                    }
                }
                .pointerInput(state.editUri) {
                    if (state.editUri == null) return@pointerInput
                    detectTapGestures(onDoubleTap = { viewModel.toggleEditDoubleTapZoom() })
                },
            contentAlignment = Alignment.Center
        ) {
            val preview = if (state.showOriginalCompare) state.editOriginalPreview else state.editGradedPreview
            if (preview != null) {
                Image(
                    bitmap = preview.asImageBitmap(),
                    contentDescription = "调色预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .fillMaxSize()
                        .graphicsLayer(
                            scaleX = state.editZoom,
                            scaleY = state.editZoom,
                            translationX = state.editPanX,
                            translationY = state.editPanY
                        )
                )
                // Top-left zoom badge
                if (state.editZoom > 1.05f) {
                    Text(
                        text = String.format("%.1f×（双击复位）", state.editZoom),
                        color = StudioGold,
                        fontSize = 10.sp,
                        fontFamily = FontFamily.Monospace,
                        modifier = Modifier
                            .align(Alignment.TopStart)
                            .padding(8.dp)
                            .background(Color.Black.copy(alpha = 0.65f), RoundedCornerShape(10.dp))
                            .padding(horizontal = 8.dp, vertical = 3.dp)
                    )
                }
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
                    StudioPill(label = "放弃", active = false, onClick = { viewModel.discardEditDraft() })
                }
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("暗房调色 · 胶片 LUT · 文字贴纸", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("支持双指放大缩小、9项调色、13款胶片、横竖排文字与边框水印", color = Color.White.copy(alpha = 0.6f), fontSize = 11.sp)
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
            Spacer(Modifier.height(6.dp))
            // Toggle between 调色 & 文字/贴纸
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                StudioPill("调色 & LUT", editorMode == 0) { editorMode = 0 }
                StudioPill("文字 / 贴纸 (${state.overlays.size})", editorMode == 1) { editorMode = 1 }
            }
            Spacer(Modifier.height(6.dp))

            if (editorMode == 0) {
                // Film & Custom LUT strip
                LazyRow(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    contentPadding = PaddingValues(horizontal = 2.dp)
                ) {
                    items(BuiltInFilmLook.entries) { look ->
                        val active = state.selectedLookLabel == look.label
                        StudioPill(label = look.label, active = active) {
                            viewModel.selectBuiltInEditLook(look)
                        }
                    }
                    items(savedLuts, key = { it.id }) { saved ->
                        val active = state.selectedLookLabel == "LUT: ${saved.name}"
                        StudioPill(label = saved.name, active = active) {
                            viewModel.selectSavedEditLut(saved)
                        }
                    }
                }

                Spacer(Modifier.height(6.dp))
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(190.dp)
                        .background(StudioCard, RoundedCornerShape(10.dp))
                        .verticalScroll(rememberScrollState())
                        .padding(horizontal = 12.dp, vertical = 6.dp)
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
            } else {
                // Text & Emoji Overlay Editor (matching iOS PhotoOverlayRenderer)
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(225.dp)
                        .background(StudioCard, RoundedCornerShape(10.dp))
                        .verticalScroll(rememberScrollState())
                        .padding(10.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        OutlinedTextField(
                            value = textDraft,
                            onValueChange = { textDraft = it },
                            label = { Text("输入图片文字", fontSize = 11.sp) },
                            singleLine = true,
                            colors = darkTextFieldColors(),
                            modifier = Modifier.weight(1f)
                        )
                        Button(
                            onClick = {
                                viewModel.addTextOverlay(textDraft)
                                textDraft = ""
                            },
                            colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                        ) { Text("添加", fontWeight = FontWeight.Bold) }
                    }

                    // Quick emoji stickers
                    LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        items(PhotoOverlayRenderer.quickEmojis) { emoji ->
                            StudioPill(emoji, active = false) { viewModel.addEmojiOverlay(emoji) }
                        }
                    }

                    // Active overlay layers strip
                    if (state.overlays.isNotEmpty()) {
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            items(state.overlays, key = { it.id }) { item ->
                                StudioPill(
                                    label = item.content.take(8),
                                    active = item.id == state.selectedOverlayId
                                ) { viewModel.selectOverlay(item.id) }
                            }
                            if (selectedOverlay != null) {
                                item {
                                    StudioPill("删除当前", active = false) { viewModel.deleteSelectedOverlay() }
                                }
                            }
                        }
                    }

                    if (selectedOverlay != null) {
                        Text("提示：单指在上方图片上直接拖动即可移动当前文字位置", color = StudioGold, fontSize = 10.sp)
                        if (!selectedOverlay.isEmoji) {
                            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                items(PhotoTextFontStyle.entries) { font ->
                                    StudioPill(font.label, selectedOverlay.fontStyle == font) {
                                        viewModel.updateSelectedOverlay { it.copy(fontStyle = font) }
                                    }
                                }
                                items(PhotoTextDirection.entries) { dir ->
                                    StudioPill(dir.label, selectedOverlay.direction == dir) {
                                        viewModel.updateSelectedOverlay { it.copy(direction = dir) }
                                    }
                                }
                                item {
                                    StudioPill("底框", selectedOverlay.hasBackground) {
                                        viewModel.updateSelectedOverlay { it.copy(hasBackground = !it.hasBackground) }
                                    }
                                }
                            }
                            // 8 color swatches
                            LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                items(PhotoTextSwatch.entries) { sw ->
                                    Box(
                                        modifier = Modifier
                                            .size(26.dp)
                                            .clip(CircleShape)
                                            .background(Color(sw.argb))
                                            .border(
                                                width = if (selectedOverlay.swatch == sw) 2.5.dp else 1.dp,
                                                color = if (selectedOverlay.swatch == sw) StudioGold else Color.White.copy(alpha = 0.4f),
                                                shape = CircleShape
                                            )
                                            .clickable { viewModel.updateSelectedOverlay { it.copy(swatch = sw) } }
                                    )
                                }
                            }
                        }
                        StudioSliderRow("字号", String.format("%.1f×", selectedOverlay.scale), selectedOverlay.scale, 0.4f..3.0f) { v ->
                            viewModel.updateSelectedOverlay { it.copy(scale = v) }
                        }
                        StudioSliderRow("旋转", "${selectedOverlay.rotationDeg.toInt()}°", selectedOverlay.rotationDeg, -180f..180f) { v ->
                            viewModel.updateSelectedOverlay { it.copy(rotationDeg = v) }
                        }
                        StudioSliderRow("透明度", "${(selectedOverlay.opacity * 100).toInt()}%", selectedOverlay.opacity, 0.2f..1f) { v ->
                            viewModel.updateSelectedOverlay { it.copy(opacity = v) }
                        }
                    }
                }
            }

            Spacer(Modifier.height(6.dp))
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { viewModel.resetAdjustments() },
                    colors = ButtonDefaults.buttonColors(containerColor = StudioChip, contentColor = Color.White),
                    modifier = Modifier.weight(0.32f)
                ) { Text("重置") }
                Button(
                    onClick = { viewModel.exportEditedPhoto() },
                    enabled = !state.isBusy,
                    colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                    modifier = Modifier.weight(0.68f)
                ) { Text("导出高清照片到相册", fontWeight = FontWeight.Bold) }
            }
        }
    }
}

// ==================== 2. LIVE PHOTO STUDIO (SINGLE + 3-IN-1 + PREVIEW) ====================

@Composable
private fun LivePhotoPane(
    state: CreativeUiState,
    viewModel: CreativeStudioViewModel,
    onPickVideoForSlot: (Int) -> Unit
) {
    val frames = state.livePreviewFrames
    var playIndex by remember { mutableIntStateOf(0) }
    var liveEditorMode by remember { mutableIntStateOf(0) } // 0 = 片段/滤镜, 1 = 艺术文字
    var liveTextDraft by remember { mutableStateOf("") }
    val selectedLiveOverlay = state.liveOverlays.firstOrNull { it.id == state.liveSelectedOverlayId }

    LaunchedEffect(frames.size, state.isLivePlaying, state.liveClipDurationMs) {
        if (frames.isEmpty() || !state.isLivePlaying) return@LaunchedEffect
        val frameDelay = (state.liveClipDurationMs / frames.size.coerceAtLeast(1)).coerceIn(80L, 300L)
        while (true) {
            playIndex = (playIndex + 1) % frames.size
            delay(frameDelay)
        }
    }

    val activeSlot = state.liveSlots.getOrElse(state.liveActiveSlotIndex) { state.liveSlots.first() }
    val hasAnyVideo = if (state.liveMode == LiveLayoutMode.SINGLE) {
        state.liveSlots.first().uri != null
    } else {
        state.liveSlots.any { it.uri != null }
    }

    Column(modifier = Modifier.fillMaxSize()) {
        // Animated Live Photo preview canvas (supports finger drag to position text when in text mode)
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard)
                .pointerInput(liveEditorMode, state.liveSelectedOverlayId, frames.isNotEmpty()) {
                    if (liveEditorMode != 1 || state.liveSelectedOverlayId == null || frames.isEmpty()) return@pointerInput
                    detectTransformGestures { _, pan, _, _ ->
                        if (pan != Offset.Zero) {
                            val w = size.width.toFloat().coerceAtLeast(1f)
                            val h = size.height.toFloat().coerceAtLeast(1f)
                            viewModel.updateSelectedLiveOverlay { item ->
                                item.copy(
                                    normX = (item.normX + pan.x / w).coerceIn(0.05f, 0.95f),
                                    normY = (item.normY + pan.y / h).coerceIn(0.05f, 0.95f)
                                )
                            }
                        }
                    }
                },
            contentAlignment = Alignment.Center
        ) {
            if (frames.isNotEmpty()) {
                val frameIdx = if (state.isLivePlaying) {
                    playIndex % frames.size
                } else {
                    (state.liveCoverRatio * (frames.size - 1)).roundToInt().coerceIn(0, frames.size - 1)
                }
                Image(
                    bitmap = frames[frameIdx].asImageBitmap(),
                    contentDescription = "Live 实况图预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize()
                )
                // Top-left LIVE badge
                Text(
                    text = if (state.isLivePlaying) "● LIVE 实况预览" else "❚❚ 封面帧预览",
                    color = StudioGold,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .padding(8.dp)
                        .background(Color.Black.copy(alpha = 0.7f), RoundedCornerShape(12.dp))
                        .padding(horizontal = 9.dp, vertical = 4.dp)
                )
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                ) {
                    StudioPill(
                        label = if (state.isLivePlaying) "暂停看封面" else "播放实况",
                        active = state.isLivePlaying
                    ) { viewModel.toggleLivePlay() }
                    StudioPill(label = "放弃", active = false) { viewModel.discardLiveDraft() }
                }
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.padding(18.dp)) {
                    Text("Live 实况图工作室（单图 & 三合一）", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("支持单视频转实况、3 段视频拼成 1 张竖版实况，导出标准 Android 动态照片（相册/小红书通用）", color = Color.White.copy(alpha = 0.62f), fontSize = 11.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = { onPickVideoForSlot(0) },
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) { Text("选择第 1 段视频", fontWeight = FontWeight.SemiBold) }
                }
            }
        }

        Spacer(Modifier.height(6.dp))
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            StudioPill("片段 & 滤镜", liveEditorMode == 0) { liveEditorMode = 0 }
            StudioPill("艺术文字 / 贴纸 (${state.liveOverlays.size})", liveEditorMode == 1) { liveEditorMode = 1 }
        }
        Spacer(Modifier.height(6.dp))

        // Controls card
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .height(225.dp)
                .background(StudioCard, RoundedCornerShape(10.dp))
                .verticalScroll(rememberScrollState())
                .padding(10.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            if (liveEditorMode == 1) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    OutlinedTextField(
                        value = liveTextDraft,
                        onValueChange = { liveTextDraft = it },
                        label = { Text("给实况图添加艺术文字", fontSize = 11.sp) },
                        singleLine = true,
                        colors = darkTextFieldColors(),
                        modifier = Modifier.weight(1f)
                    )
                    Button(
                        onClick = {
                            viewModel.addLiveTextOverlay(liveTextDraft)
                            liveTextDraft = ""
                        },
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) { Text("添加", fontWeight = FontWeight.Bold) }
                }
                LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    items(PhotoOverlayRenderer.quickEmojis) { emoji ->
                        StudioPill(emoji, active = false) { viewModel.addLiveEmojiOverlay(emoji) }
                    }
                }
                if (state.liveOverlays.isNotEmpty()) {
                    LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                        items(state.liveOverlays, key = { it.id }) { item ->
                            StudioPill(item.content.take(8), item.id == state.liveSelectedOverlayId) {
                                viewModel.selectLiveOverlay(item.id)
                            }
                        }
                        if (selectedLiveOverlay != null) {
                            item {
                                StudioPill("删除当前", active = false) { viewModel.deleteSelectedLiveOverlay() }
                            }
                        }
                    }
                }
                if (selectedLiveOverlay != null) {
                    Text("提示：单指在上方实况画面上直接拖动即可移动文字位置", color = StudioGold, fontSize = 10.sp)
                    if (!selectedLiveOverlay.isEmoji) {
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            items(PhotoTextFontStyle.entries) { font ->
                                StudioPill(font.label, selectedLiveOverlay.fontStyle == font) {
                                    viewModel.updateSelectedLiveOverlay { it.copy(fontStyle = font) }
                                }
                            }
                        }
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                            items(PhotoTextDirection.entries) { dir ->
                                StudioPill(dir.label, selectedLiveOverlay.direction == dir) {
                                    viewModel.updateSelectedLiveOverlay { it.copy(direction = dir) }
                                }
                            }
                            item {
                                StudioPill("底框", selectedLiveOverlay.hasBackground) {
                                    viewModel.updateSelectedLiveOverlay { it.copy(hasBackground = !it.hasBackground) }
                                }
                            }
                        }
                        LazyRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            items(PhotoTextSwatch.entries) { sw ->
                                Box(
                                    modifier = Modifier
                                        .size(26.dp)
                                        .clip(CircleShape)
                                        .background(Color(sw.argb))
                                        .border(
                                            width = if (selectedLiveOverlay.swatch == sw) 2.5.dp else 1.dp,
                                            color = if (selectedLiveOverlay.swatch == sw) StudioGold else Color.White.copy(alpha = 0.4f),
                                            shape = CircleShape
                                        )
                                        .clickable { viewModel.updateSelectedLiveOverlay { it.copy(swatch = sw) } }
                                )
                            }
                        }
                    }
                    StudioSliderRow("字号", String.format("%.1f×", selectedLiveOverlay.scale), selectedLiveOverlay.scale, 0.4f..3.0f) { v ->
                        viewModel.updateSelectedLiveOverlay { it.copy(scale = v) }
                    }
                    StudioSliderRow("旋转", "${selectedLiveOverlay.rotationDeg.toInt()}°", selectedLiveOverlay.rotationDeg, -180f..180f) { v ->
                        viewModel.updateSelectedLiveOverlay { it.copy(rotationDeg = v) }
                    }
                    StudioSliderRow("透明度", "${(selectedLiveOverlay.opacity * 100).toInt()}%", selectedLiveOverlay.opacity, 0.2f..1f) { v ->
                        viewModel.updateSelectedLiveOverlay { it.copy(opacity = v) }
                    }
                }
            } else {
            // Mode & Border selector
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                LiveLayoutMode.entries.forEach { mode ->
                    StudioPill(mode.label, state.liveMode == mode) { viewModel.setLiveMode(mode) }
                }
            }
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                LiveBorderStyle.entries.forEach { border ->
                    StudioPill(border.label, state.liveBorder == border) { viewModel.setLiveBorder(border) }
                }
            }

            // Video slots selector (1 slot for single mode, 3 slots for 3-in-1 mode)
            val visibleSlots = if (state.liveMode == LiveLayoutMode.SINGLE) listOf(state.liveSlots.first()) else state.liveSlots
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                visibleSlots.forEach { slot ->
                    val selected = state.liveActiveSlotIndex == slot.index
                    Column(
                        modifier = Modifier
                            .weight(1f)
                            .clip(RoundedCornerShape(8.dp))
                            .background(if (selected) Color(0xFF28241A) else StudioChip)
                            .border(1.dp, if (selected) StudioGold else Color.White.copy(alpha = 0.14f), RoundedCornerShape(8.dp))
                            .clickable {
                                viewModel.selectLiveSlot(slot.index)
                                if (slot.uri == null) onPickVideoForSlot(slot.index)
                            }
                            .padding(8.dp),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        Text(
                            text = slot.title,
                            color = if (selected) StudioGold else Color.White,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Bold
                        )
                        Text(
                            text = if (slot.uri != null) String.format("已选 %.1fs", slot.durationMs / 1000f) else "+ 选择视频",
                            color = Color.White.copy(alpha = 0.7f),
                            fontSize = 10.sp
                        )
                        if (slot.uri != null) {
                            Spacer(Modifier.height(4.dp))
                            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                                Text(
                                    text = "换",
                                    color = StudioGold,
                                    fontSize = 10.sp,
                                    modifier = Modifier.clickable { onPickVideoForSlot(slot.index) }
                                )
                                Text(
                                    text = "清",
                                    color = Color(0xFFFF6B6B),
                                    fontSize = 10.sp,
                                    modifier = Modifier.clickable { viewModel.clearLiveSlot(slot.index) }
                                )
                            }
                        }
                    }
                }
            }

            // Trim start for currently active slot
            if (activeSlot.uri != null && activeSlot.durationMs > 500L) {
                val maxStart = (activeSlot.durationMs - 500L).coerceAtLeast(500L).toFloat()
                StudioSliderRow(
                    label = "${activeSlot.title.take(2)}起点",
                    valueText = String.format("%.1fs", activeSlot.startMs / 1000f),
                    value = activeSlot.startMs.toFloat().coerceIn(0f, maxStart),
                    range = 0f..maxStart
                ) { v -> viewModel.updateLiveSlotStartMs(activeSlot.index, v.toLong()) }
            }

            StudioSliderRow(
                label = "实况时长",
                valueText = String.format("%.1fs", state.liveClipDurationMs / 1000f),
                value = state.liveClipDurationMs.toFloat(),
                range = 1500f..5000f
            ) { v -> viewModel.updateLiveDurationMs(v.toLong()) }

            StudioSliderRow(
                label = "封面位置",
                valueText = "${(state.liveCoverRatio * 100).toInt()}%",
                value = state.liveCoverRatio,
                range = 0f..1f
            ) { v -> viewModel.updateLiveCoverRatio(v) }

            // 13 Built-in film looks for Live Photo
            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                items(BuiltInFilmLook.entries) { look ->
                    StudioPill(look.label, state.liveLook == look) { viewModel.updateLiveLook(look) }
                }
            }
            }
        }

        Spacer(Modifier.height(6.dp))
        Button(
            onClick = { viewModel.exportLivePhoto() },
            enabled = hasAnyVideo && !state.isBusy,
            colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
            modifier = Modifier.fillMaxWidth()
        ) {
            Text(
                text = if (state.liveMode == LiveLayoutMode.THREE_PANEL) "导出三合一 Live 实况图到相册" else "导出 Live 实况图到相册",
                fontWeight = FontWeight.Bold
            )
        }
    }
}

// ==================== 3. COLLAGE (WITH PINCH ZOOM) ====================

@Composable
private fun CollagePane(
    state: CreativeUiState,
    viewModel: CreativeStudioViewModel,
    onPickPhotos: () -> Unit
) {
    val cfg = state.collageConfig
    var zoom by remember { mutableFloatStateOf(1f) }
    var panX by remember { mutableFloatStateOf(0f) }
    var panY by remember { mutableFloatStateOf(0f) }

    Column(modifier = Modifier.fillMaxSize()) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
                .clip(RoundedCornerShape(12.dp))
                .background(StudioCard)
                .pointerInput(state.collagePreview) {
                    if (state.collagePreview == null) return@pointerInput
                    detectTransformGestures { _, pan, z, _ ->
                        val next = (zoom * z).coerceIn(1f, 4f)
                        zoom = next
                        if (next <= 1.01f) {
                            panX = 0f; panY = 0f
                        } else {
                            val maxX = size.width * (next - 1f) / 2f
                            val maxY = size.height * (next - 1f) / 2f
                            panX = (panX + pan.x).coerceIn(-maxX, maxX)
                            panY = (panY + pan.y).coerceIn(-maxY, maxY)
                        }
                    }
                }
                .pointerInput(state.collagePreview) {
                    if (state.collagePreview == null) return@pointerInput
                    detectTapGestures(onDoubleTap = {
                        zoom = if (zoom > 1.2f) 1f else 2.2f
                        panX = 0f; panY = 0f
                    })
                },
            contentAlignment = Alignment.Center
        ) {
            val preview = state.collagePreview
            if (preview != null) {
                Image(
                    bitmap = preview.asImageBitmap(),
                    contentDescription = "拼图预览",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .fillMaxSize()
                        .graphicsLayer(scaleX = zoom, scaleY = zoom, translationX = panX, translationY = panY)
                )
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                ) {
                    StudioPill(label = "重选 (${state.collageUris.size})", active = false, onClick = onPickPhotos)
                    StudioPill(label = "放弃", active = false) { viewModel.discardCollageDraft() }
                }
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("多图电影长图 & 网格拼图", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("支持 2～9 张照片，竖拼长图/横拼/九宫格与底部签名", color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = onPickPhotos,
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) { Text("选择 2～9 张照片", fontWeight = FontWeight.SemiBold) }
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
                        StudioPill(label = layout.label, active = cfg.layout == layout) {
                            viewModel.updateCollageConfig { it.copy(layout = layout) }
                        }
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Text("底色", color = Color.White.copy(alpha = 0.7f), fontSize = 11.sp)
                    CollageBackground.entries.forEach { bg ->
                        StudioPill(label = bg.label, active = cfg.background == bg) {
                            viewModel.updateCollageConfig { it.copy(background = bg) }
                        }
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
                    colors = darkTextFieldColors(),
                    modifier = Modifier.fillMaxWidth()
                )
            }
            Spacer(Modifier.height(8.dp))
            Button(
                onClick = { viewModel.exportCollage() },
                enabled = !state.isBusy,
                colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                modifier = Modifier.fillMaxWidth()
            ) { Text("导出高清拼图到相册", fontWeight = FontWeight.Bold) }
        }
    }
}

// ==================== 4. VIDEO TO GIF & FRAME GRAB ====================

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
                Row(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(8.dp)
                ) {
                    StudioPill(label = "换视频", active = false, onClick = onPickVideo)
                    StudioPill(label = "放弃", active = false) { viewModel.discardGifDraft() }
                }
            } else {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    Text("视频转 GIF 动图 & 高清抽帧", color = Color.White, fontSize = 16.sp, fontWeight = FontWeight.SemiBold)
                    Spacer(Modifier.height(6.dp))
                    Text("可截取片段、叠加 FL/胶片风格、自定义帧率与宽度", color = Color.White.copy(alpha = 0.6f), fontSize = 12.sp)
                    Spacer(Modifier.height(14.dp))
                    Button(
                        onClick = onPickVideo,
                        colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black)
                    ) { Text("从手机相册选择视频", fontWeight = FontWeight.SemiBold) }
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
                ) { Text("当前帧存图") }
                Button(
                    onClick = { viewModel.exportGif() },
                    enabled = !state.isBusy,
                    colors = ButtonDefaults.buttonColors(containerColor = StudioGold, contentColor = Color.Black),
                    modifier = Modifier.weight(0.58f)
                ) { Text("导出 GIF 动图到相册", fontWeight = FontWeight.Bold) }
            }
        }
    }
}

@Composable
private fun darkTextFieldColors() = OutlinedTextFieldDefaults.colors(
    focusedTextColor = Color.White,
    unfocusedTextColor = Color.White,
    focusedBorderColor = StudioGold,
    unfocusedBorderColor = Color.White.copy(alpha = 0.35f),
    focusedLabelColor = StudioGold,
    unfocusedLabelColor = Color.White.copy(alpha = 0.65f),
    cursorColor = StudioGold
)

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
    modifier: Modifier = Modifier,
    onClick: () -> Unit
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
