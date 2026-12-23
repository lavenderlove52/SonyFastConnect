package com.sonyfastconnect.android.ui

import android.graphics.Bitmap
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
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.sonyfastconnect.android.gallery.ExportBorderStyle
import com.sonyfastconnect.android.gallery.ExportWatermarkConfig
import com.sonyfastconnect.android.gallery.GalleryFormatFilter
import com.sonyfastconnect.android.gallery.GalleryViewModel
import com.sonyfastconnect.android.monitor.CubeLut3D
import com.sonyfastconnect.protocol.SonyUsbCameraSession
import com.sonyfastconnect.protocol.UsbCameraMediaItem

@Composable
fun GalleryScreen(
    galleryViewModel: GalleryViewModel,
    session: SonyUsbCameraSession?,
    isConnected: Boolean,
    activeLut: CubeLut3D?,
    activeLookName: String
) {
    val context = LocalContext.current
    val state by galleryViewModel.uiState.collectAsState()
    var showWatermarkDialog by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        galleryViewModel.initWatermarkPrefs(context)
    }

    LaunchedEffect(isConnected) {
        if (isConnected && state.items.isEmpty() && !state.isLoadingList) {
            galleryViewModel.refreshList(session)
        }
    }

    if (showWatermarkDialog) {
        WatermarkSettingsDialog(
            initial = state.watermarkConfig,
            onDismiss = { showWatermarkDialog = false },
            onSave = { updated ->
                galleryViewModel.updateWatermarkConfig(context, updated)
                showWatermarkDialog = false
            }
        )
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
    ) {
        // Top Header & Format Filter
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 12.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text("USB 有线相册", color = Color.White, fontSize = 15.sp, fontWeight = FontWeight.Bold)
            Spacer(Modifier.weight(1f))
            for (f in GalleryFormatFilter.entries) {
                val active = state.filter == f
                Surface(
                    color = if (active) Color.White else Color(0xFF222226),
                    shape = RoundedCornerShape(12.dp),
                    modifier = Modifier
                        .padding(start = 6.dp)
                        .clickable { galleryViewModel.setFilter(f) }
                ) {
                    Text(
                        text = f.label,
                        color = if (active) Color.Black else Color.White,
                        fontSize = 11.sp,
                        fontWeight = FontWeight.SemiBold,
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp)
                    )
                }
            }
            Spacer(Modifier.width(8.dp))
            Text(
                text = if (state.watermarkConfig.isActive) "边框✓" else "边框/水印",
                color = if (state.watermarkConfig.isActive) Color(0xFFFFD166) else Color.White.copy(alpha = 0.85f),
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                modifier = Modifier
                    .clip(RoundedCornerShape(12.dp))
                    .background(Color(0xFF222226))
                    .clickable { showWatermarkDialog = true }
                    .padding(horizontal = 8.dp, vertical = 4.dp)
            )
            Spacer(Modifier.width(8.dp))
            Text(
                text = "刷新",
                color = Color(0xFFFFD166),
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                modifier = Modifier.clickable(enabled = !state.isLoadingList && !state.isExporting) {
                    galleryViewModel.refreshList(session)
                }
            )
        }

        // Optional: bake FL / FL2 / FL3 / .cube LUT into exported JPEGs
        if (activeLut != null) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Color(0xFF19141F))
                    .clickable { galleryViewModel.toggleApplyLutToJpeg() }
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = if (state.applyActiveLutToJpeg) "☑ 导出 JPG 自动套用当前滤镜（$activeLookName）"
                    else "☐ 导出 JPG 时套用当前滤镜（$activeLookName）",
                    color = Color.White.copy(alpha = 0.9f),
                    fontSize = 12.sp
                )
            }
        }

        // Progress / Status Banner
        val banner = if (state.isExporting) state.exportProgress else state.statusMessage
        if (!banner.isNullOrBlank()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Color(0xFF1A1A1E))
                    .padding(horizontal = 12.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = banner,
                    color = Color.White.copy(alpha = 0.85f),
                    fontSize = 12.sp,
                    modifier = Modifier.weight(1f)
                )
                if (state.isExporting) {
                    Text(
                        text = "取消",
                        color = Color(0xFFFF5252),
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .padding(start = 10.dp)
                            .clickable { galleryViewModel.cancelExport() }
                    )
                }
            }
        }

        // 3-Column Grid
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f),
            contentAlignment = Alignment.Center
        ) {
            val displayed = state.filteredItems
            if (state.isLoadingList && displayed.isEmpty()) {
                CircularProgressIndicator(color = Color(0xFFFFD166))
            } else if (displayed.isEmpty()) {
                Text(
                    text = if (isConnected) "暂无可显示文件，点击右上角刷新" else "请先用 USB 连接索尼相机",
                    color = Color.White.copy(alpha = 0.55f),
                    fontSize = 13.sp
                )
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(3),
                    contentPadding = PaddingValues(3.dp),
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                    verticalArrangement = Arrangement.spacedBy(3.dp),
                    modifier = Modifier.fillMaxSize()
                ) {
                    items(displayed, key = { it.handle }) { item ->
                        GalleryThumbCell(
                            item = item,
                            isSelected = item.handle in state.selectedHandles,
                            loadThumb = {
                                galleryViewModel.loadThumbnail(session, item, context.cacheDir)
                            },
                            initialThumb = galleryViewModel.getCachedThumb(item.handle),
                            onToggle = { galleryViewModel.toggleSelection(item.handle) }
                        )
                    }
                }
            }
        }

        // Bottom Export Bar when items are selected
        if (state.selectedHandles.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Color(0xFF121214))
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Text(
                    text = "已选 ${state.selectedHandles.size} 项",
                    color = Color.White,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.SemiBold
                )
                Spacer(Modifier.width(12.dp))
                Text(
                    text = "清空",
                    color = Color.White.copy(alpha = 0.65f),
                    fontSize = 12.sp,
                    modifier = Modifier.clickable { galleryViewModel.clearSelection() }
                )
                Spacer(Modifier.weight(1f))
                Button(
                    enabled = !state.isExporting && isConnected,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = Color(0xFFFFD166),
                        contentColor = Color.Black
                    ),
                    onClick = { galleryViewModel.exportSelected(context, session, activeLut) }
                ) {
                    Text(
                        text = if (state.isExporting) "导出中..." else "USB 高速保存到相册",
                        fontWeight = FontWeight.Bold,
                        fontSize = 12.sp
                    )
                }
            }
        }
    }
}

@Composable
private fun GalleryThumbCell(
    item: UsbCameraMediaItem,
    isSelected: Boolean,
    initialThumb: Bitmap?,
    loadThumb: suspend () -> Bitmap?,
    onToggle: () -> Unit
) {
    var bitmap by remember(item.handle) { mutableStateOf(initialThumb) }
    LaunchedEffect(item.handle) {
        if (bitmap == null) {
            bitmap = loadThumb()
        }
    }

    Box(
        modifier = Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(4.dp))
            .background(Color(0xFF1E1E22))
            .then(if (isSelected) Modifier.border(2.dp, Color(0xFFFFD166), RoundedCornerShape(4.dp)) else Modifier)
            .clickable(onClick = onToggle)
    ) {
        val img = bitmap
        if (img != null) {
            Image(
                bitmap = img.asImageBitmap(),
                contentDescription = item.fileName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize()
            )
        }
        // Selection indicator
        Box(
            modifier = Modifier
                .align(Alignment.TopStart)
                .padding(5.dp)
                .size(18.dp)
                .clip(CircleShape)
                .background(if (isSelected) Color(0xFFFFD166) else Color.Black.copy(alpha = 0.45f))
                .border(1.5.dp, Color.White, CircleShape)
        )
        // Format badge
        Text(
            text = item.fileExtension.uppercase(),
            color = Color.White,
            fontSize = 9.sp,
            fontWeight = FontWeight.Bold,
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .padding(4.dp)
                .background(
                    if (item.isJpeg) Color(0xCC1E88E5) else Color(0xAA000000),
                    RoundedCornerShape(4.dp)
                )
                .padding(horizontal = 4.dp, vertical = 1.dp)
        )
    }
}

@Composable
private fun WatermarkSettingsDialog(
    initial: ExportWatermarkConfig,
    onDismiss: () -> Unit,
    onSave: (ExportWatermarkConfig) -> Unit
) {
    var style by remember { mutableStateOf(initial.borderStyle) }
    var customText by remember { mutableStateOf(initial.customText) }
    var showModel by remember { mutableStateOf(initial.showCameraModel) }
    var showDate by remember { mutableStateOf(initial.showDate) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("导图边框与自定义水印（JPG）", fontSize = 16.sp, fontWeight = FontWeight.Bold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    for (s in ExportBorderStyle.entries) {
                        val active = style == s
                        Surface(
                            color = if (active) Color(0xFFFFD166) else Color(0xFF2A2A2E),
                            shape = RoundedCornerShape(10.dp),
                            modifier = Modifier.clickable { style = s }
                        ) {
                            Text(
                                text = s.label,
                                color = if (active) Color.Black else Color.White,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 6.dp)
                            )
                        }
                    }
                }
                OutlinedTextField(
                    value = customText,
                    onValueChange = { customText = it },
                    label = { Text("自定义签名 / 水印文字（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth()
                )
                Text(
                    text = (if (showModel) "☑ " else "☐ ") + "显示相机型号（如 ILCE-6400 / ILCE-7M5）",
                    fontSize = 13.sp,
                    modifier = Modifier.clickable { showModel = !showModel }
                )
                Text(
                    text = (if (showDate) "☑ " else "☐ ") + "显示拍摄日期",
                    fontSize = 13.sp,
                    modifier = Modifier.clickable { showDate = !showDate }
                )
            }
        },
        confirmButton = {
            TextButton(onClick = {
                onSave(
                    ExportWatermarkConfig(
                        borderStyle = style,
                        customText = customText,
                        showCameraModel = showModel,
                        showDate = showDate
                    )
                )
            }) { Text("保存") }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text("取消") }
        }
    )
}
