package com.sonyfastconnect.android.ui

import android.content.res.Configuration
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.gestures.detectTransformGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.OutlinedTextField
import com.sonyfastconnect.android.monitor.BuiltInCameraPresets
import com.sonyfastconnect.android.monitor.CameraScenePreset
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import kotlin.math.roundToInt
import com.sonyfastconnect.android.monitor.BuiltInFilmLook
import com.sonyfastconnect.android.monitor.MonitorUiState
import com.sonyfastconnect.android.monitor.MonitorViewModel
import com.sonyfastconnect.android.monitor.SavedCubeLut
import com.sonyfastconnect.protocol.SonyDeviceProperty
import com.sonyfastconnect.protocol.SonyPropertyCode

private val CameraGold = Color(0xFFFFD166)
private val DeckBg = Color(0xFF121214)
private val ChipBg = Color(0xFF222226)

@Composable
fun MonitorScreen(
    viewModel: MonitorViewModel,
    onScanUsb: () -> Unit,
    onDisconnect: () -> Unit = { viewModel.disconnect() },
    onPickCubeLut: () -> Unit
) {
    val state by viewModel.uiState.collectAsState()
    var lutToDelete by remember { mutableStateOf<SavedCubeLut?>(null) }
    var showSceneTips by remember { mutableStateOf(false) }
    var showPresetsDialog by remember { mutableStateOf(false) }
    var showDiagnosticsDialog by remember { mutableStateOf(false) }
    val isLandscape = LocalConfiguration.current.orientation == Configuration.ORIENTATION_LANDSCAPE

    if (showSceneTips) {
        SceneTipsDialog(onDismiss = { showSceneTips = false })
    }

    if (showDiagnosticsDialog) {
        DiagnosticsDialog(
            reportProvider = { viewModel.buildDiagnosticReport() },
            onDismiss = { showDiagnosticsDialog = false }
        )
    }

    if (showPresetsDialog) {
        OneTapPresetsDialog(
            customPresets = state.customPresets,
            isConnected = state.isConnected,
            isApplying = state.isApplyingPreset,
            onApply = { preset ->
                viewModel.applyScenePreset(preset)
                showPresetsDialog = false
            },
            onSaveCurrent = { name ->
                viewModel.saveCurrentAsPreset(name)
            },
            onDeleteCustom = { id ->
                viewModel.deleteCustomPreset(id)
            },
            onQuickLockMf = {
                viewModel.quickLockMF()
                showPresetsDialog = false
            },
            onDismiss = { showPresetsDialog = false }
        )
    }

    if (lutToDelete != null) {
        val target = lutToDelete!!
        AlertDialog(
            onDismissRequest = { lutToDelete = null },
            title = { Text("删除 LUT") },
            text = { Text("确定删除已保存的「${target.name}」吗？") },
            confirmButton = {
                TextButton(onClick = {
                    viewModel.deleteSavedLut(target)
                    lutToDelete = null
                }) { Text("删除", color = Color(0xFFE53935)) }
            },
            dismissButton = {
                TextButton(onClick = { lutToDelete = null }) { Text("取消") }
            }
        )
    }

    if (isLandscape) {
        // Landscape Pro Monitor Layout: full-height viewfinder left, compact control rail right
        Row(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .padding(horizontal = 6.dp, vertical = 4.dp)
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .fillMaxHeight()
            ) {
                TopStatusBar(
                    state = state,
                    onScanUsb = onScanUsb,
                    onDisconnect = onDisconnect,
                    onCycleFps = { viewModel.cycleMaxFps() },
                    onOpenPresets = { showPresetsDialog = true },
                    onOpenTips = { showSceneTips = true },
                    onOpenDiagnostics = { showDiagnosticsDialog = true }
                )
                ViewfinderBox(
                    state = state,
                    viewModel = viewModel,
                    onScanUsb = onScanUsb,
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                        .padding(4.dp)
                )
            }
            Column(
                modifier = Modifier
                    .width(240.dp)
                    .fillMaxHeight()
                    .background(DeckBg, RoundedCornerShape(12.dp))
                    .padding(vertical = 6.dp),
                verticalArrangement = Arrangement.SpaceBetween
            ) {
                LutStrip(
                    state = state,
                    onSelectBuiltIn = { viewModel.selectBuiltInLook(it) },
                    onSelectSaved = { viewModel.selectSavedLut(it) },
                    onLongPressSaved = { lutToDelete = it },
                    onPickCubeLut = onPickCubeLut
                )
                InlinePropertyWheel(
                    state = state,
                    onSet = { c, v -> viewModel.setPropertyValue(c, v) },
                    onStep = { c, d -> viewModel.stepPropertyValue(c, d) }
                )
                BottomControlDeck(
                    state = state,
                    onSelectProp = { viewModel.selectProperty(it) },
                    onShutter = { viewModel.triggerShutter() },
                    onToggleRec = { viewModel.toggleRecord() },
                    onStepMf = { viewModel.stepManualFocusSync(it) }
                )
            }
        }
    } else {
        // Portrait Layout
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black)
                .padding(vertical = 6.dp)
        ) {
            TopStatusBar(
                state = state,
                onScanUsb = onScanUsb,
                onDisconnect = onDisconnect,
                onCycleFps = { viewModel.cycleMaxFps() },
                onOpenPresets = { showPresetsDialog = true },
                onOpenTips = { showSceneTips = true },
                onOpenDiagnostics = { showDiagnosticsDialog = true }
            )
            ViewfinderBox(
                state = state,
                viewModel = viewModel,
                onScanUsb = onScanUsb,
                modifier = Modifier
                    .fillMaxWidth()
                    .weight(1f)
                    .padding(horizontal = 8.dp, vertical = 6.dp)
            )
            LutStrip(
                state = state,
                onSelectBuiltIn = { viewModel.selectBuiltInLook(it) },
                onSelectSaved = { viewModel.selectSavedLut(it) },
                onLongPressSaved = { lutToDelete = it },
                onPickCubeLut = onPickCubeLut
            )
            InlinePropertyWheel(
                    state = state,
                    onSet = { c, v -> viewModel.setPropertyValue(c, v) },
                    onStep = { c, d -> viewModel.stepPropertyValue(c, d) }
                )
            BottomControlDeck(
                state = state,
                onSelectProp = { viewModel.selectProperty(it) },
                onShutter = { viewModel.triggerShutter() },
                onToggleRec = { viewModel.toggleRecord() },
                onStepMf = { viewModel.stepManualFocusSync(it) }
            )
        }
    }
}

@Composable
private fun ViewfinderBox(
    state: MonitorUiState,
    viewModel: MonitorViewModel,
    onScanUsb: () -> Unit,
    modifier: Modifier
) {
    val frame = state.liveFrame
    val borderColor = if (state.isRecording) Color(0xFFE53935) else Color.Transparent

    Box(
        modifier = modifier
            .clip(RoundedCornerShape(12.dp))
            .background(Color(0xFF141416))
            .then(
                if (state.isRecording) Modifier.border(2.5.dp, borderColor, RoundedCornerShape(12.dp))
                else Modifier
            )
            .pointerInput(state.isConnected, frame?.width, frame?.height) {
                if (!state.isConnected) return@pointerInput
                detectTransformGestures { _, pan, zoom, _ ->
                    if (zoom != 1f || pan != Offset.Zero) {
                        viewModel.applyZoomAndPan(
                            zoomChange = zoom,
                            panDx = pan.x,
                            panDy = pan.y,
                            containerW = size.width.toFloat(),
                            containerH = size.height.toFloat()
                        )
                    }
                }
            }
            .pointerInput(state.isConnected, state.zoomScale, state.panX, state.panY, frame?.width, frame?.height) {
                if (!state.isConnected || frame == null) return@pointerInput
                detectTapGestures(
                    onDoubleTap = { viewModel.toggleDoubleTapZoom() },
                    onTap = { tap ->
                        val rect = fittedImageRect(
                            containerW = size.width.toFloat(),
                            containerH = size.height.toFloat(),
                            imgW = frame.width.toFloat(),
                            imgH = frame.height.toFloat()
                        )
                        // Invert zoom + pan transform around container center
                        val cx = size.width / 2f
                        val cy = size.height / 2f
                        val unzoomedX = (tap.x - cx - state.panX) / state.zoomScale + cx
                        val unzoomedY = (tap.y - cy - state.panY) / state.zoomScale + cy
                        if (rect.width > 1f && rect.height > 1f && rect.contains(Offset(unzoomedX, unzoomedY))) {
                            val nx = ((unzoomedX - rect.left) / rect.width).coerceIn(0f, 1f)
                            val ny = ((unzoomedY - rect.top) / rect.height).coerceIn(0f, 1f)
                            viewModel.touchFocus(nx, ny)
                        }
                    }
                )
            },
        contentAlignment = Alignment.Center
    ) {
        if (frame != null) {
            // Draw directly on Canvas without key() teardown to eliminate 30fps recomposition flicker
            Canvas(
                modifier = Modifier
                    .fillMaxSize()
                    .graphicsLayer(
                        scaleX = state.zoomScale,
                        scaleY = state.zoomScale,
                        translationX = state.panX,
                        translationY = state.panY
                    )
            ) {
                // Read frameVersion inside draw scope so Compose invalidates draw in-place
                @Suppress("UNUSED_VARIABLE")
                val v = state.frameVersion
                val rect = fittedImageRect(size.width, size.height, frame.width.toFloat(), frame.height.toFloat())
                drawImage(
                    image = frame.asImageBitmap(),
                    dstOffset = IntOffset(rect.left.roundToInt(), rect.top.roundToInt()),
                    dstSize = IntSize(
                        rect.width.roundToInt().coerceAtLeast(1),
                        rect.height.roundToInt().coerceAtLeast(1)
                    )
                )
            }
        } else if (state.isConnecting) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                CircularProgressIndicator(color = CameraGold)
                Spacer(Modifier.height(10.dp))
                Text(state.statusText, color = Color.White.copy(alpha = 0.8f), fontSize = 13.sp)
            }
        } else {
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                modifier = Modifier.padding(24.dp)
            ) {
                Text(
                    text = "Sony USB 有线监视器 & 遥控",
                    color = Color.White,
                    fontSize = 17.sp,
                    fontWeight = FontWeight.SemiBold
                )
                Spacer(Modifier.height(8.dp))
                Text(
                    text = state.statusText,
                    color = Color.White.copy(alpha = 0.65f),
                    fontSize = 13.sp
                )
                Spacer(Modifier.height(16.dp))
                Button(
                    onClick = onScanUsb,
                    colors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = Color.Black)
                ) {
                    Text("扫描并连接 USB 相机", fontWeight = FontWeight.SemiBold)
                }
                Spacer(Modifier.height(10.dp))
                Button(
                    onClick = { viewModel.startDemoMode() },
                    colors = ButtonDefaults.buttonColors(containerColor = CameraGold, contentColor = Color.Black)
                ) {
                    Text("离线演示模式（无相机体验）", fontWeight = FontWeight.SemiBold)
                }
            }
        }

        // Touch AF gold reticle projected onto exact fitted + zoomed + panned image rect, sized by FOCUS_AREA
        val focus = state.focusPoint
        val focusAreaRaw = (state.properties[SonyPropertyCode.FOCUS_AREA]?.currentInt ?: 0x0102L).toInt() and 0xFFFF
        if (focus != null && frame != null) {
            Canvas(modifier = Modifier.fillMaxSize()) {
                val rect = fittedImageRect(size.width, size.height, frame.width.toFloat(), frame.height.toFloat())
                val rawX = rect.left + focus.first * rect.width
                val rawY = rect.top + focus.second * rect.height
                val cx = size.width / 2f
                val cy = size.height / 2f
                val drawX = (rawX - cx) * state.zoomScale + cx + state.panX
                val drawY = (rawY - cy) * state.zoomScale + cy + state.panY
                val sidePx = minOf(rect.width, rect.height)
                val minBoxPx = 14.dp.toPx()
                val (boxW, boxH) = when (focusAreaRaw) {
                    0x0001, 0x0201 -> (rect.width * 0.44f).coerceAtLeast(24.dp.toPx()) to (rect.height * 0.34f).coerceAtLeast(24.dp.toPx())
                    0x0002, 0x0202 -> (sidePx * 0.28f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0003, 0x0203 -> (sidePx * 0.14f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0105, 0x0208 -> (sidePx * 0.042f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0101, 0x0204 -> (sidePx * 0.062f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0102, 0x0205 -> (sidePx * 0.105f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0103, 0x0206 -> (sidePx * 0.165f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0106, 0x0209 -> (sidePx * 0.23f).coerceAtLeast(minBoxPx).let { it to it }
                    0x0104, 0x0207 -> (sidePx * 0.075f).coerceAtLeast(minBoxPx).let { it to it }
                    else -> (sidePx * 0.105f).coerceAtLeast(minBoxPx).let { it to it }
                }
                drawRect(
                    color = CameraGold,
                    topLeft = Offset(drawX - boxW / 2f, drawY - boxH / 2f),
                    size = Size(boxW, boxH),
                    style = Stroke(width = 1.8.dp.toPx())
                )
                // Outer dashed hint for Expanded Spot (0x0104 / 0x0207)
                if (focusAreaRaw == 0x0104 || focusAreaRaw == 0x0207) {
                    val outerW = boxW * 1.55f
                    val outerH = boxH * 1.55f
                    drawRect(
                        color = CameraGold.copy(alpha = 0.65f),
                        topLeft = Offset(drawX - outerW / 2f, drawY - outerH / 2f),
                        size = Size(outerW, outerH),
                        style = Stroke(width = 1.1.dp.toPx())
                    )
                }
            }
        }

        // Top-left REC Timer & Cancel Tracking pill
        if (state.isConnected) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(8.dp)
            ) {
                if (state.isRecording) {
                    val mins = state.recordingSeconds / 60
                    val secs = state.recordingSeconds % 60
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier
                            .background(Color.Black.copy(alpha = 0.78f), RoundedCornerShape(12.dp))
                            .padding(horizontal = 8.dp, vertical = 4.dp)
                    ) {
                        Box(
                            modifier = Modifier
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(Color(0xFFE53935))
                        )
                        Spacer(Modifier.width(5.dp))
                        Text(
                            text = String.format("REC %02d:%02d", mins, secs),
                            color = Color.White,
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
                if (state.hasTouchTracking) {
                    HudAssistPill(
                        label = "取消追踪",
                        active = true,
                        activeColor = CameraGold,
                        onClick = { viewModel.cancelTouchTracking() }
                    )
                }
            }
        }

        // Top-right Pro Monitor Assist HUD (Zoom / Histogram / Peaking / Zebra)
        if (state.isConnected) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(5.dp),
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(8.dp)
            ) {
                HudAssistPill(
                    label = if (state.zoomScale > 1.05f) String.format("%.1f×", state.zoomScale) else "放大",
                    active = state.zoomScale > 1.05f,
                    activeColor = CameraGold,
                    onClick = { viewModel.cycleZoom() }
                )
                val areaLabel = state.properties[SonyPropertyCode.FOCUS_AREA]?.formattedCurrentValue() ?: "对焦区"
                HudAssistPill(
                    label = areaLabel,
                    active = true,
                    activeColor = Color(0xFF26A69A),
                    onClick = { viewModel.cycleFocusAreaSize() }
                )
                HudAssistPill(
                    label = "直方图",
                    active = state.showHistogram,
                    activeColor = Color(0xFF2196F3),
                    onClick = { viewModel.toggleHistogram() }
                )
                HudAssistPill(
                    label = "峰值",
                    active = state.showFocusPeaking,
                    activeColor = Color(0xFFE53935),
                    onClick = { viewModel.toggleFocusPeaking() }
                )
                HudAssistPill(
                    label = "锁MF",
                    active = state.properties[SonyPropertyCode.FOCUS_MODE]?.currentInt == 0x0001L,
                    activeColor = CameraGold,
                    onClick = { viewModel.quickLockMF() }
                )
                HudAssistPill(
                    label = "斑马",
                    active = state.showZebra,
                    activeColor = Color(0xFFFF9800),
                    onClick = { viewModel.toggleZebra() }
                )
            }
        }

        // Bottom-right Real-time 64-bin Luminance Histogram
        val hist = state.histogramBins
        if (state.isConnected && state.showHistogram && hist != null && hist.isNotEmpty()) {
            Canvas(
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .padding(10.dp)
                    .size(width = 104.dp, height = 40.dp)
                    .clip(RoundedCornerShape(6.dp))
                    .background(Color.Black.copy(alpha = 0.6f))
                    .padding(4.dp)
            ) {
                val path = Path().apply {
                    val stepX = size.width / (hist.size - 1).coerceAtLeast(1)
                    moveTo(0f, size.height)
                    for (i in hist.indices) {
                        val x = i * stepX
                        val y = size.height * (1f - hist[i].coerceIn(0f, 1f))
                        lineTo(x, y)
                    }
                    lineTo(size.width, size.height)
                    close()
                }
                drawPath(path, color = Color.White.copy(alpha = 0.8f))
            }
        }

        // Bottom-left status toast
        if (state.isConnected) {
            Text(
                text = state.statusText,
                color = Color.White.copy(alpha = 0.85f),
                fontSize = 11.sp,
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .padding(10.dp)
                    .background(Color.Black.copy(alpha = 0.6f), RoundedCornerShape(8.dp))
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun LutStrip(
    state: MonitorUiState,
    onSelectBuiltIn: (BuiltInFilmLook) -> Unit,
    onSelectSaved: (SavedCubeLut) -> Unit,
    onLongPressSaved: (SavedCubeLut) -> Unit,
    onPickCubeLut: () -> Unit
) {
    LazyRow(
        contentPadding = PaddingValues(horizontal = 12.dp, vertical = 4.dp),
        horizontalArrangement = Arrangement.spacedBy(6.dp),
        modifier = Modifier
            .fillMaxWidth()
            .background(Color.Black)
    ) {
        items(BuiltInFilmLook.entries) { look ->
            val selected = state.activeLookName == look.label
            Surface(
                color = if (selected) Color(0xFF9C27B0) else ChipBg,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier.clickable { onSelectBuiltIn(look) }
            ) {
                Text(
                    text = look.label,
                    color = Color.White,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                )
            }
        }
        items(state.savedLuts, key = { it.id }) { saved ->
            val selected = state.activeLookName == "LUT: ${saved.name}"
            Surface(
                color = if (selected) Color(0xFF9C27B0) else ChipBg,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier.combinedClickable(
                    onClick = { onSelectSaved(saved) },
                    onLongClick = { onLongPressSaved(saved) }
                )
            ) {
                Text(
                    text = saved.name,
                    color = Color.White,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                )
            }
        }
        item {
            Surface(
                color = ChipBg,
                shape = RoundedCornerShape(14.dp),
                modifier = Modifier.clickable(onClick = onPickCubeLut)
            ) {
                Text(
                    text = "+ 导入 .cube",
                    color = CameraGold,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp)
                )
            }
        }
    }
}

@Composable
private fun InlinePropertyWheel(
    state: MonitorUiState,
    onSet: (Int, Long) -> Unit,
    onStep: (Int, Int) -> Unit
) {
    val activeProp = state.activePropCode?.let { state.properties[it] }
    if (activeProp != null && activeProp.isInteractive) {
        if (activeProp.settableValues.isEmpty() && activeProp.supportsStepControl) {
            // α6400 / BIONZ X (0xC8) step-only exposure controls (ISO / Shutter / Aperture / EV)
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(DeckBg)
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.SpaceEvenly,
                verticalAlignment = Alignment.CenterVertically
            ) {
                val steps = listOf(-3 to "-3档", -1 to "-1档", 1 to "+1档", 3 to "+3档")
                steps.take(2).forEach { (delta, label) ->
                    Surface(
                        color = ChipBg,
                        shape = RoundedCornerShape(14.dp),
                        modifier = Modifier.clickable { onStep(activeProp.code, delta) }
                    ) {
                        Text(
                            text = label,
                            color = Color.White,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)
                        )
                    }
                }
                Text(
                    text = activeProp.formattedCurrentValue(),
                    color = CameraGold,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Bold,
                    fontFamily = FontFamily.Monospace
                )
                steps.drop(2).forEach { (delta, label) ->
                    Surface(
                        color = ChipBg,
                        shape = RoundedCornerShape(14.dp),
                        modifier = Modifier.clickable { onStep(activeProp.code, delta) }
                    ) {
                        Text(
                            text = label,
                            color = Color.White,
                            fontSize = 12.sp,
                            fontWeight = FontWeight.SemiBold,
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)
                        )
                    }
                }
            }
            return
        }
        LazyRow(
            contentPadding = PaddingValues(horizontal = 12.dp, vertical = 6.dp),
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier
                .fillMaxWidth()
                .background(DeckBg)
        ) {
            items(activeProp.settableValues) { value ->
                val selected = value == activeProp.currentInt
                Surface(
                    color = if (selected) CameraGold else ChipBg,
                    shape = RoundedCornerShape(16.dp),
                    modifier = Modifier.clickable { onSet(activeProp.code, value) }
                ) {
                    Text(
                        text = SonyDeviceProperty.format(activeProp.code, value),
                        color = if (selected) Color.Black else Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 7.dp)
                    )
                }
            }
        }
    }
}

@Composable
private fun TopStatusBar(
    state: MonitorUiState,
    onScanUsb: () -> Unit,
    onDisconnect: () -> Unit,
    onCycleFps: () -> Unit,
    onOpenPresets: () -> Unit,
    onOpenTips: () -> Unit,
    onOpenDiagnostics: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 10.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(
            text = state.deviceSummary?.model ?: "未连接",
            color = Color.White,
            fontSize = 13.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.weight(1f, fill = false)
        )
        val batt = state.properties[SonyPropertyCode.BATTERY_LEVEL]?.currentInt
        if (batt != null && batt in 0..100) {
            Spacer(Modifier.width(5.dp))
            Text(
                text = "$batt%",
                color = if (batt > 20) Color.White.copy(alpha = 0.8f) else Color.Red,
                fontSize = 11.sp,
                fontFamily = FontFamily.Monospace,
                maxLines = 1,
                softWrap = false
            )
        }
        Spacer(Modifier.weight(1f))
        Text(
            text = "偏好",
            color = Color.Black,
            fontSize = 11.sp,
            fontWeight = FontWeight.Bold,
            maxLines = 1,
            softWrap = false,
            modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(CameraGold)
                .clickable(onClick = onOpenPresets)
                .padding(horizontal = 7.dp, vertical = 4.dp)
        )
        Spacer(Modifier.width(5.dp))
        Text(
            text = "速查",
            color = CameraGold,
            fontSize = 11.sp,
            fontWeight = FontWeight.SemiBold,
            maxLines = 1,
            softWrap = false,
            modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(ChipBg)
                .clickable(onClick = onOpenTips)
                .padding(horizontal = 7.dp, vertical = 4.dp)
        )
        Spacer(Modifier.width(4.dp))
        Text(
            text = "日志",
            color = Color.White.copy(alpha = 0.8f),
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            maxLines = 1,
            softWrap = false,
            modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(ChipBg)
                .clickable(onClick = onOpenDiagnostics)
                .padding(horizontal = 6.dp, vertical = 4.dp)
        )
        Spacer(Modifier.width(4.dp))
        if (state.isConnected) {
            Text(
                text = "${state.fps}fps",
                color = CameraGold,
                fontSize = 11.sp,
                fontFamily = FontFamily.Monospace,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier
                    .clip(RoundedCornerShape(10.dp))
                    .background(ChipBg)
                    .clickable(onClick = onCycleFps)
                    .padding(horizontal = 7.dp, vertical = 4.dp)
            )
            Spacer(Modifier.width(5.dp))
            Text(
                text = "断开",
                color = Color(0xFFFF8A80),
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier
                    .clip(RoundedCornerShape(10.dp))
                    .background(Color(0x33E53935))
                    .clickable(onClick = onDisconnect)
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
        } else {
            Text(
                text = "连接 USB",
                color = Color.Black,
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                softWrap = false,
                modifier = Modifier
                    .clip(RoundedCornerShape(10.dp))
                    .background(Color.White)
                    .clickable(onClick = onScanUsb)
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
        }
    }
}

@Composable
private fun BottomControlDeck(
    state: MonitorUiState,
    onSelectProp: (Int) -> Unit,
    onShutter: () -> Unit,
    onToggleRec: () -> Unit,
    onStepMf: suspend (Int) -> Unit
) {
    val hasLegacyStyle = state.properties[SonyPropertyCode.CREATIVE_LOOK] == null &&
        state.properties[SonyPropertyCode.LEGACY_CREATIVE_STYLE] != null
    val styleCodeAndLabel = if (hasLegacyStyle) {
        SonyPropertyCode.LEGACY_CREATIVE_STYLE to "创意风格"
    } else {
        SonyPropertyCode.CREATIVE_LOOK to "创意外观"
    }
    val quickCodes = listOf(
        SonyPropertyCode.SHUTTER_SPEED to "快门",
        SonyPropertyCode.F_NUMBER to "光圈",
        SonyPropertyCode.ISO to "ISO",
        SonyPropertyCode.EXPOSURE_BIAS to "EV",
        SonyPropertyCode.WHITE_BALANCE to "WB",
        SonyPropertyCode.FOCUS_MODE to "对焦",
        SonyPropertyCode.FOCUS_AREA to "对焦区域",
        SonyPropertyCode.DRIVE_MODE to "连拍/驱动",
        styleCodeAndLabel,
        SonyPropertyCode.PICTURE_PROFILE to "PP"
    )

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(DeckBg)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(10.dp)
    ) {
        LazyRow(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            items(quickCodes) { (code, label) ->
                val prop = state.properties[code]
                val interactive = prop?.isInteractive == true
                val active = state.activePropCode == code && interactive
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    modifier = Modifier
                        .clip(RoundedCornerShape(10.dp))
                        .background(if (active) CameraGold else ChipBg)
                        .clickable(enabled = interactive) { onSelectProp(code) }
                        .padding(horizontal = 12.dp, vertical = 6.dp)
                ) {
                    Text(
                        text = label,
                        fontSize = 10.sp,
                        color = if (active) Color.Black.copy(alpha = 0.7f) else Color.White.copy(alpha = if (interactive) 0.65f else 0.35f)
                    )
                    Text(
                        text = prop?.formattedCurrentValue() ?: "--",
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        fontFamily = FontFamily.Monospace,
                        color = if (active) Color.Black else Color.White.copy(alpha = if (interactive) 1f else 0.45f),
                        maxLines = 1
                    )
                }
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceEvenly
        ) {
            MfStepButton(label = "MF -", enabled = state.isConnected, step = -2, onStep = onStepMf)

            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(60.dp)
                    .clip(CircleShape)
                    .border(3.dp, Color.White, CircleShape)
                    .padding(5.dp)
                    .clip(CircleShape)
                    .background(if (state.isConnected) Color.White else Color.Gray)
                    .clickable(enabled = state.isConnected && !state.isBusyAction, onClick = onShutter)
            ) {}

            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(48.dp)
                    .clip(CircleShape)
                    .border(2.dp, Color.White.copy(alpha = 0.7f), CircleShape)
                    .padding(8.dp)
                    .clip(if (state.isRecording) RoundedCornerShape(6.dp) else CircleShape)
                    .background(if (state.isConnected) Color(0xFFE53935) else Color.DarkGray)
                    .clickable(enabled = state.isConnected && !state.isBusyAction, onClick = onToggleRec)
            ) {}

            MfStepButton(label = "MF +", enabled = state.isConnected, step = 2, onStep = onStepMf)
        }
    }
}

@Composable
private fun MfStepButton(
    label: String,
    enabled: Boolean,
    step: Int,
    onStep: suspend (Int) -> Unit
) {
    val scope = rememberCoroutineScope()
    var isPressed by remember { mutableStateOf(false) }

    Surface(
        color = if (isPressed) CameraGold else ChipBg,
        shape = RoundedCornerShape(16.dp),
        modifier = Modifier.pointerInput(enabled, step) {
            if (!enabled) return@pointerInput
            detectTapGestures(
                onPress = {
                    isPressed = true
                    // Sequential suspend calls: each 0xD2D1 waits for the previous USB response
                    // before firing the next step, preventing command backlog after release.
                    val driveJob = scope.launch {
                        onStep(step)
                        delay(120)
                        while (true) {
                            onStep(step)
                            delay(80)
                        }
                    }
                    try {
                        tryAwaitRelease()
                    } finally {
                        driveJob.cancel()
                        isPressed = false
                    }
                }
            )
        }
    ) {
        Text(
            text = label,
            color = when {
                !enabled -> Color.White.copy(alpha = 0.35f)
                isPressed -> Color.Black
                else -> Color.White
            },
            fontSize = 12.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp)
        )
    }
}

@Composable
private fun HudAssistPill(
    label: String,
    active: Boolean,
    activeColor: Color,
    onClick: () -> Unit
) {
    val textColor = if (active && activeColor == CameraGold) Color.Black else Color.White
    Surface(
        color = if (active) activeColor else Color.Black.copy(alpha = 0.6f),
        shape = RoundedCornerShape(12.dp),
        modifier = Modifier.clickable(onClick = onClick)
    ) {
        Text(
            text = label,
            color = textColor,
            fontSize = 10.sp,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.padding(horizontal = 8.dp, vertical = 4.dp)
        )
    }
}

private fun fittedImageRect(containerW: Float, containerH: Float, imgW: Float, imgH: Float): Rect {
    if (containerW <= 0f || containerH <= 0f || imgW <= 0f || imgH <= 0f) {
        return Rect(0f, 0f, containerW, containerH)
    }
    val scale = minOf(containerW / imgW, containerH / imgH)
    val w = imgW * scale
    val h = imgH * scale
    val left = (containerW - w) / 2f
    val top = (containerH - h) / 2f
    return Rect(left, top, left + w, top + h)
}

@Composable
private fun OneTapPresetsDialog(
    customPresets: List<CameraScenePreset>,
    isConnected: Boolean,
    isApplying: Boolean,
    onApply: (CameraScenePreset) -> Unit,
    onSaveCurrent: (String) -> Unit,
    onDeleteCustom: (String) -> Unit,
    onQuickLockMf: () -> Unit,
    onDismiss: () -> Unit
) {
    var newName by remember { mutableStateOf("") }
    val allPresets = remember(customPresets) { customPresets + BuiltInCameraPresets.all }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("一键套用偏好参数", fontSize = 16.sp, fontWeight = FontWeight.Bold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                if (isConnected) {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        OutlinedTextField(
                            value = newName,
                            onValueChange = { newName = it },
                            placeholder = { Text("名称（如：我的车拍）", fontSize = 12.sp) },
                            singleLine = true,
                            modifier = Modifier.weight(1f)
                        )
                        Button(
                            onClick = {
                                onSaveCurrent(newName)
                                newName = ""
                            },
                            colors = ButtonDefaults.buttonColors(containerColor = CameraGold, contentColor = Color.Black)
                        ) {
                            Text("存当前", fontSize = 11.sp, fontWeight = FontWeight.Bold)
                        }
                    }
                }

                LazyColumn(
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(max = 360.dp)
                ) {
                    items(allPresets, key = { it.id }) { preset ->
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            modifier = Modifier
                                .fillMaxWidth()
                                .background(Color(0xFF1A1A1E), RoundedCornerShape(10.dp))
                                .padding(10.dp)
                        ) {
                            Column(modifier = Modifier.weight(1f)) {
                                Text(
                                    text = (if (preset.isCustom) "★ " else "") + preset.name,
                                    color = Color.White,
                                    fontSize = 13.sp,
                                    fontWeight = FontWeight.Bold
                                )
                                Text(
                                    text = preset.summary,
                                    color = Color.White.copy(alpha = 0.68f),
                                    fontSize = 11.sp
                                )
                            }
                            if (preset.isCustom) {
                                Text(
                                    text = "删",
                                    color = Color(0xFFFF5252),
                                    fontSize = 11.sp,
                                    modifier = Modifier
                                        .clickable { onDeleteCustom(preset.id) }
                                        .padding(horizontal = 8.dp, vertical = 6.dp)
                                )
                            }
                            Surface(
                                color = CameraGold,
                                shape = RoundedCornerShape(10.dp),
                                modifier = Modifier.clickable(enabled = !isApplying) { onApply(preset) }
                            ) {
                                Text(
                                    text = "套用",
                                    color = Color.Black,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Bold,
                                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 6.dp)
                                )
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            if (isConnected) {
                TextButton(onClick = onQuickLockMf) { Text("一键切 MF 锁焦") }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("关闭") }
        }
    )
}

@Composable
private fun DiagnosticsDialog(
    reportProvider: () -> String,
    onDismiss: () -> Unit
) {
    val clipboard = LocalClipboardManager.current
    var reportText by remember { mutableStateOf(reportProvider()) }
    var copied by remember { mutableStateOf(false) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("USB-PTP 实时诊断日志", fontSize = 15.sp, fontWeight = FontWeight.Bold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = "如遇参数无法调整或拍照异常，点击「一键复制」发给我即可 100% 精准定位。",
                    fontSize = 11.sp,
                    color = Color.White.copy(alpha = 0.72f)
                )
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = 160.dp, max = 340.dp)
                        .clip(RoundedCornerShape(8.dp))
                        .background(Color(0xFF101014))
                        .padding(8.dp)
                        .verticalScroll(rememberScrollState())
                ) {
                    Text(
                        text = reportText,
                        color = Color(0xFFE0E0E0),
                        fontSize = 10.sp,
                        fontFamily = FontFamily.Monospace,
                        lineHeight = 14.sp
                    )
                }
            }
        },
        confirmButton = {
            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                TextButton(onClick = {
                    reportText = reportProvider()
                    copied = false
                }) { Text("刷新") }
                TextButton(onClick = {
                    clipboard.setText(AnnotatedString(reportText))
                    copied = true
                }) { Text(if (copied) "已复制✓" else "一键复制", color = CameraGold) }
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("关闭") }
        }
    )
}
