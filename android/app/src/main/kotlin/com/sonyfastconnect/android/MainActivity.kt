package com.sonyfastconnect.android

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.OpenableColumns
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.material3.Text
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.lifecycleScope
import com.sonyfastconnect.android.creative.CreativeStudioViewModel
import com.sonyfastconnect.android.gallery.GalleryViewModel
import com.sonyfastconnect.android.monitor.MonitorViewModel
import com.sonyfastconnect.android.ui.CreativeStudioScreen
import com.sonyfastconnect.android.ui.GalleryScreen
import com.sonyfastconnect.android.ui.MonitorScreen
import com.sonyfastconnect.android.usb.AndroidUsbBulkTransport
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {
    private val viewModel: MonitorViewModel by viewModels()
    private val galleryViewModel: GalleryViewModel by viewModels()
    private val creativeViewModel: CreativeStudioViewModel by viewModels()
    private lateinit var usbManager: UsbManager

    private val cubeLutPicker = registerForActivityResult(ActivityResultContracts.OpenDocument()) { uri: Uri? ->
        if (uri == null) return@registerForActivityResult
        lifecycleScope.launch(Dispatchers.IO) {
            runCatching {
                val (fileName, fileSize) = resolveFileMeta(uri)
                if (fileSize > 10L * 1024 * 1024) {
                    error("文件过大（>10 MB），请选择标准 .cube LUT 文件")
                }
                val text = contentResolver.openInputStream(uri)?.bufferedReader()?.use { it.readText() }
                    ?: error("无法读取所选文件")
                viewModel.loadCustomCubeLut(fileName.removeSuffix(".cube").removeSuffix(".CUBE"), text)
            }
        }
    }

    private val usbReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            when (intent.action) {
                ACTION_USB_PERMISSION -> {
                    val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                    val device = intent.usbDeviceExtra()
                        ?: usbManager.deviceList.values.firstOrNull {
                            it.vendorId == AndroidUsbBulkTransport.SONY_VENDOR_ID && usbManager.hasPermission(it)
                        }
                    if (granted && device != null) {
                        viewModel.connectUsbDevice(usbManager, device)
                    } else if (!granted) {
                        viewModel.reportStatus("未授予 USB 权限，请重新点击连接并在系统弹窗点「确定」")
                    } else {
                        viewModel.reportStatus("USB 权限回调未找到相机，请重新点击连接")
                    }
                }
                UsbManager.ACTION_USB_DEVICE_ATTACHED -> {
                    val device = intent.usbDeviceExtra()
                    if (device != null && device.vendorId == AndroidUsbBulkTransport.SONY_VENDOR_ID) {
                        requestOrConnect(device)
                    }
                }
                UsbManager.ACTION_USB_DEVICE_DETACHED -> {
                    val detached = intent.usbDeviceExtra()
                    val connectedId = viewModel.uiState.value.connectedDeviceId
                    if (detached == null || detached.deviceId == connectedId || detached.vendorId == AndroidUsbBulkTransport.SONY_VENDOR_ID) {
                        viewModel.disconnect(force = true)
                        galleryViewModel.onDisconnected()
                    }
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        usbManager = getSystemService(Context.USB_SERVICE) as UsbManager
        viewModel.initStores(this)

        val filter = IntentFilter().apply {
            addAction(ACTION_USB_PERMISSION)
            addAction(UsbManager.ACTION_USB_DEVICE_ATTACHED)
            addAction(UsbManager.ACTION_USB_DEVICE_DETACHED)
        }
        // RECEIVER_EXPORTED is required on Android 13–15 (especially HyperOS/ColorOS/OriginOS)
        // so system-sent USB permission & attach/detach broadcasts are not silently dropped.
        ContextCompat.registerReceiver(this, usbReceiver, filter, ContextCompat.RECEIVER_EXPORTED)

        setContent {
            var selectedTab by remember { mutableIntStateOf(0) }
            val monitorState by viewModel.uiState.collectAsState()

            // Keep screen awake while actively monitoring a connected Sony camera.
            LaunchedEffect(monitorState.isConnected, selectedTab) {
                if (monitorState.isConnected && selectedTab == 0) {
                    window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                } else {
                    window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                }
            }

            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color.Black)
                    .safeDrawingPadding()
            ) {
                Box(modifier = Modifier.weight(1f)) {
                    when (selectedTab) {
                        0 -> MonitorScreen(
                            viewModel = viewModel,
                            onScanUsb = { scanAndConnectSonyUsb() },
                            onDisconnect = {
                                viewModel.disconnect()
                                galleryViewModel.onDisconnected()
                            },
                            onPickCubeLut = { cubeLutPicker.launch(arrayOf("*/*")) }
                        )
                        1 -> GalleryScreen(
                            galleryViewModel = galleryViewModel,
                            session = viewModel.currentSession,
                            isConnected = monitorState.isConnected && !monitorState.isDemoMode,
                            activeLut = viewModel.currentActiveLut,
                            activeLookName = monitorState.activeLookName
                        )
                        else -> CreativeStudioScreen(
                            viewModel = creativeViewModel,
                            savedLuts = monitorState.savedLuts
                        )
                    }
                }

                // Bottom Tab Bar (pauses LiveView automatically when leaving Monitor tab)
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .background(Color(0xFF0E0E10))
                        .padding(vertical = 10.dp),
                    horizontalArrangement = Arrangement.SpaceEvenly,
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    val tabs = listOf("监视器 & 遥控", "USB 相册", "创作暗房")
                    tabs.forEachIndexed { idx, title ->
                        val active = selectedTab == idx
                        Text(
                            text = title,
                            color = if (active) Color(0xFFFFD166) else Color.White.copy(alpha = 0.55f),
                            fontSize = 13.sp,
                            fontWeight = if (active) FontWeight.Bold else FontWeight.Medium,
                            modifier = Modifier
                                .clickable {
                                    if (selectedTab != idx) {
                                        selectedTab = idx
                                        if (idx == 0) {
                                            viewModel.resumeLiveViewFromGallery()
                                        } else {
                                            viewModel.pauseLiveViewForGallery()
                                        }
                                    }
                                }
                                .padding(horizontal = 14.dp, vertical = 4.dp)
                        )
                    }
                }
            }
        }

        // Auto-connect if launched via USB_DEVICE_ATTACHED intent or if camera is already plugged in
        intent?.usbDeviceExtra()?.let { requestOrConnect(it) } ?: scanAndConnectSonyUsb()
    }

    override fun onStart() {
        super.onStart()
        viewModel.resumeFromBackground()
    }

    override fun onStop() {
        super.onStop()
        viewModel.pauseForBackground()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        intent.usbDeviceExtra()?.let { requestOrConnect(it) }
    }

    override fun onDestroy() {
        super.onDestroy()
        runCatching { unregisterReceiver(usbReceiver) }
    }

    private fun scanAndConnectSonyUsb() {
        val devices = usbManager.deviceList.values
        val sonyDevice = devices.firstOrNull {
            it.vendorId == AndroidUsbBulkTransport.SONY_VENDOR_ID
        }
        if (sonyDevice == null) {
            if (devices.isEmpty()) {
                viewModel.reportStatus("未检测到 USB 设备：请确认手机已开启 OTG、数据线支持传输且相机已开机")
            } else {
                val vids = devices.joinToString(", ") { "0x${it.vendorId.toString(16)}" }
                viewModel.reportStatus("检测到 ${devices.size} 个 USB 设备（$vids），未发现 Sony 相机，请确认相机 USB 模式为「电脑遥控」")
            }
            return
        }
        requestOrConnect(sonyDevice)
    }

    private fun requestOrConnect(device: UsbDevice) {
        if (usbManager.hasPermission(device)) {
            viewModel.connectUsbDevice(usbManager, device)
        } else {
            viewModel.reportStatus("已发现 ${device.productName ?: "Sony 相机"}，请在弹窗中授予 USB 权限...")
            val baseFlags = PendingIntent.FLAG_UPDATE_CURRENT
            val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                baseFlags or PendingIntent.FLAG_MUTABLE
            } else {
                baseFlags
            }
            val pi = PendingIntent.getBroadcast(
                this,
                device.deviceId,
                Intent(ACTION_USB_PERMISSION).setPackage(packageName),
                flags
            )
            usbManager.requestPermission(device, pi)
        }
    }

    private fun resolveFileMeta(uri: Uri): Pair<String, Long> {
        var name = uri.lastPathSegment ?: "CustomLUT"
        var size = -1L
        contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nIdx >= 0) name = cursor.getString(nIdx) ?: name
                if (sIdx >= 0) size = cursor.getLong(sIdx)
            }
        }
        return name to size
    }

    private fun Intent.usbDeviceExtra(): UsbDevice? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            getParcelableExtra(UsbManager.EXTRA_DEVICE, UsbDevice::class.java)
        } else {
            @Suppress("DEPRECATION")
            getParcelableExtra(UsbManager.EXTRA_DEVICE)
        }

    companion object {
        private const val ACTION_USB_PERMISSION = "com.sonyfastconnect.android.USB_PERMISSION"
    }
}
