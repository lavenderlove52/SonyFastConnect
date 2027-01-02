package com.sonyfastconnect.android.usb

import android.hardware.usb.UsbConstants
import android.hardware.usb.UsbDevice
import android.hardware.usb.UsbDeviceConnection
import android.hardware.usb.UsbEndpoint
import android.hardware.usb.UsbInterface
import android.hardware.usb.UsbManager
import com.sonyfastconnect.protocol.UsbBulkTransport
import com.sonyfastconnect.protocol.UsbPtpException

/**
 * Android USB Host API implementation of [UsbBulkTransport] for Sony Still Image / PTP cameras
 * (α6400, A7M5, etc. in "PC Remote" USB mode).
 */
class AndroidUsbBulkTransport private constructor(
    private val connection: UsbDeviceConnection,
    private val usbInterface: UsbInterface,
    private val endpointIn: UsbEndpoint,
    private val endpointOut: UsbEndpoint
) : UsbBulkTransport {

    override val maxPacketSizeIn: Int get() = endpointIn.maxPacketSize
    override val maxPacketSizeOut: Int get() = endpointOut.maxPacketSize

    override fun bulkWrite(data: ByteArray, timeoutMs: Int) {
        var offset = 0
        if (data.isEmpty()) {
            // Zero-length packet (ZLP)
            val sent = connection.bulkTransfer(endpointOut, data, 0, timeoutMs)
            if (sent < 0) throw UsbPtpException("USB bulkWrite ZLP failed", isIoError = true)
            return
        }
        while (offset < data.size) {
            val len = minOf(data.size - offset, 16 * 1024)
            val sent = connection.bulkTransfer(endpointOut, data, offset, len, timeoutMs)
            if (sent <= 0) {
                throw UsbPtpException(
                    "USB bulkWrite failed at offset $offset/${data.size} (ret=$sent)",
                    isIoError = true
                )
            }
            offset += sent
        }
    }

    override fun bulkRead(buffer: ByteArray, timeoutMs: Int): Int {
        val read = connection.bulkTransfer(endpointIn, buffer, buffer.size, timeoutMs)
        if (read < 0) {
            throw UsbPtpException("USB bulkRead failed (timeout=${timeoutMs}ms)", isIoError = true)
        }
        return read
    }

    override fun recoverPipe() {
        // Standard USB CLEAR_FEATURE(ENDPOINT_HALT) on Bulk-Out & Bulk-In (verified required on α6400)
        runCatching {
            connection.controlTransfer(0x02, 0x01, 0, endpointOut.address, null, 0, 500)
        }
        runCatching {
            connection.controlTransfer(0x02, 0x01, 0, endpointIn.address, null, 0, 500)
        }
        // Drain any stale Bulk-In bytes left from an aborted container
        val drain = ByteArray(16 * 1024)
        for (i in 0 until 4) {
            val n = runCatching { connection.bulkTransfer(endpointIn, drain, drain.size, 80) }.getOrDefault(-1)
            if (n <= 0) break
        }
    }

    override fun close() {
        runCatching { connection.releaseInterface(usbInterface) }
        runCatching { connection.close() }
    }

    companion object {
        const val SONY_VENDOR_ID = 0x054C

        fun open(usbManager: UsbManager, device: UsbDevice): AndroidUsbBulkTransport {
            val (iface, epIn, epOut) = findPtpEndpoints(device)
                ?: throw UsbPtpException("未在 USB 设备上找到 PTP 通道，请确认相机 USB 连接模式已设为「电脑遥控」")

            val conn = usbManager.openDevice(device)
                ?: throw UsbPtpException("无法打开 USB 设备，请重新插拔数据线并授予 USB 权限")

            if (!conn.claimInterface(iface, true)) {
                conn.close()
                throw UsbPtpException("无法占用相机 USB 接口（可能被其他 App 占用）")
            }

            return AndroidUsbBulkTransport(conn, iface, epIn, epOut)
        }

        private fun findPtpEndpoints(device: UsbDevice): Triple<UsbInterface, UsbEndpoint, UsbEndpoint>? {
            val allIfaces = (0 until device.interfaceCount).map { device.getInterface(it) }
            // Reject Mass Storage (class 8) explicitly with a clear Chinese guide instead of failing with bulkWrite -1.
            if (allIfaces.isNotEmpty() &&
                allIfaces.none { it.interfaceClass == UsbConstants.USB_CLASS_STILL_IMAGE } &&
                allIfaces.all { it.interfaceClass == UsbConstants.USB_CLASS_MASS_STORAGE }
            ) {
                throw UsbPtpException("相机当前处于「海量存储器」模式，请在相机菜单将「USB 连接」切为「电脑遥控」（遥控）或「MTP」（导图）")
            }

            // Prefer standard Still Image Capture class (6), fallback to any non-mass-storage interface with Bulk-In + Bulk-Out.
            val ordered = allIfaces
                .filter { it.interfaceClass != UsbConstants.USB_CLASS_MASS_STORAGE }
                .sortedByDescending { it.interfaceClass == UsbConstants.USB_CLASS_STILL_IMAGE }

            for (iface in ordered) {
                var epIn: UsbEndpoint? = null
                var epOut: UsbEndpoint? = null
                for (i in 0 until iface.endpointCount) {
                    val ep = iface.getEndpoint(i)
                    if (ep.type == UsbConstants.USB_ENDPOINT_XFER_BULK) {
                        if (ep.direction == UsbConstants.USB_DIR_IN) epIn = ep
                        else if (ep.direction == UsbConstants.USB_DIR_OUT) epOut = ep
                    }
                }
                if (epIn != null && epOut != null) {
                    return Triple(iface, epIn, epOut)
                }
            }
            return null
        }
    }
}
