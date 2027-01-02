package com.sonyfastconnect.protocol

import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CancellationException
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertTrue

class UsbPtpProtocolTest {
    @Test
    fun encodeAndParseCommandContainer() {
        val packet = UsbPtpChannel.encodeContainer(
            type = PtpContainerType.COMMAND,
            code = PtpOpCode.OPEN_SESSION,
            transactionId = 42,
            parameters = intArrayOf(1)
        )
        assertEquals(16, packet.size)
        assertEquals(16, packet[0].toInt() and 0xFF)
        assertEquals(PtpContainerType.COMMAND, packet[4].toInt() and 0xFF)
        assertEquals(0x02, packet[6].toInt() and 0xFF)
        assertEquals(0x10, packet[7].toInt() and 0xFF)
        assertEquals(42, packet[8].toInt() and 0xFF)
    }

    @Test
    fun extractJpegStripsSonyLiveViewHeader() {
        val raw = byteArrayOf(0x00, 0x01, 0x02, 0x03, 0xFF.toByte(), 0xD8.toByte(), 0x11, 0x22, 0xFF.toByte(), 0xD9.toByte())
        val jpeg = SonyUsbCameraSession.extractJpegFromLiveViewPayload(raw)
        assertNotNull(jpeg)
        assertContentEquals(byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0x11, 0x22, 0xFF.toByte(), 0xD9.toByte()), jpeg)
    }

    @Test
    fun formatSonyProperties() {
        assertEquals("F2.8", SonyDeviceProperty.format(SonyPropertyCode.F_NUMBER, 280))
        assertEquals("F4", SonyDeviceProperty.format(SonyPropertyCode.F_NUMBER, 400))
        assertEquals("1/250", SonyDeviceProperty.format(SonyPropertyCode.SHUTTER_SPEED, (1L shl 16) or 250L))
        assertEquals("ISO 800", SonyDeviceProperty.format(SonyPropertyCode.ISO, 800))
        assertEquals("AUTO", SonyDeviceProperty.format(SonyPropertyCode.ISO, 0x00FF_FFFF))
        assertEquals("+0.7 EV", SonyDeviceProperty.format(SonyPropertyCode.EXPOSURE_BIAS, 700))
        assertEquals("点:M", SonyDeviceProperty.format(SonyPropertyCode.FOCUS_AREA, 0x0102))
        assertEquals("FL2", SonyDeviceProperty.format(SonyPropertyCode.CREATIVE_LOOK, 0x000B))
        assertEquals("标准", SonyDeviceProperty.format(SonyPropertyCode.LEGACY_CREATIVE_STYLE, 0x0001))
    }

    @Test
    fun parse9209HandlesDualEnumArraysAndArrayTypes() {
        // Property 1: F_NUMBER (UInt16, formFlag=0x02 with settable[] AND readable[])
        // Property 2: Custom AUINT16 array (0x4004, formFlag=0x00)
        // Property 3: ISO (UInt32, formFlag=0x00) -> verifies stream stayed aligned!
        val buf = ByteBuffer.allocate(128).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(3L) // count = 3

        // Prop 1: F_NUMBER
        buf.putShort(SonyPropertyCode.F_NUMBER.toShort())
        buf.putShort(0x0004) // UInt16
        buf.put(0x01)        // writable
        buf.put(0x01)        // enabled
        buf.putShort(280)    // default
        buf.putShort(400)    // current
        buf.put(0x02)        // formFlag = enum
        buf.putShort(2)      // settable count
        buf.putShort(280)
        buf.putShort(400)
        buf.putShort(1)      // readable count
        buf.putShort(560)

        // Prop 2: AUINT16 (0x4004)
        buf.putShort(0xD299.toShort())
        buf.putShort(0x4004) // AUINT16
        buf.put(0x00)
        buf.put(0x01)
        buf.putInt(2); buf.putShort(1); buf.putShort(2) // default array
        buf.putInt(1); buf.putShort(3)                  // current array
        buf.put(0x00) // formFlag = none

        // Prop 3: ISO
        buf.putShort(SonyPropertyCode.ISO.toShort())
        buf.putShort(0x0006) // UInt32
        buf.put(0x01)
        buf.put(0x01)
        buf.putInt(100)
        buf.putInt(800)
        buf.put(0x00)

        val parsed = SonyDeviceProperty.parseAllFrom9209(buf.array().copyOf(buf.position()))
        assertEquals(3, parsed.size)
        assertEquals(400L, parsed[SonyPropertyCode.F_NUMBER]?.currentInt)
        assertEquals(listOf(280L, 400L), parsed[SonyPropertyCode.F_NUMBER]?.settableValues)
        assertEquals(800L, parsed[SonyPropertyCode.ISO]?.currentInt)
    }

    @Test
    fun channelHandlesBulkInZlpAndCoalescedContainers() {
        val dataBytes = UsbPtpChannel.encodeDataContainer(PtpOpCode.GET_DEVICE_INFO, 1, byteArrayOf(1, 2, 3, 4))
        val respBytes = UsbPtpChannel.encodeContainer(PtpContainerType.RESPONSE, PtpResponseCode.OK, 1)
        // Simulate: ZLP (0 bytes) followed by DATA + RESPONSE coalesced into one read!
        val reads = ArrayDeque<ByteArray>().apply {
            add(ByteArray(0))
            add(dataBytes + respBytes)
        }
        val fake = object : UsbBulkTransport {
            override val maxPacketSizeIn = 512
            override val maxPacketSizeOut = 512
            override fun bulkWrite(data: ByteArray, timeoutMs: Int) {}
            override fun bulkRead(buffer: ByteArray, timeoutMs: Int): Int {
                val next = reads.removeFirstOrNull() ?: return 0
                System.arraycopy(next, 0, buffer, 0, next.size)
                return next.size
            }
            override fun close() {}
        }
        val resp = UsbPtpChannel(fake).execute(PtpOpCode.GET_DEVICE_INFO)
        assertEquals(PtpResponseCode.OK, resp.code)
        assertContentEquals(byteArrayOf(1, 2, 3, 4), resp.data)
    }

    @Test
    fun channelHandlesUnknownLengthDataContainer() {
        // ISO 15740 0xFFFFFFFF (-1) unknown-length DATA container terminated by a short packet (< 512)
        val header = ByteBuffer.allocate(12).order(ByteOrder.LITTLE_ENDIAN)
            .putInt(-1)
            .putShort(PtpContainerType.DATA.toShort())
            .putShort(PtpOpCode.GET_OBJECT.toShort())
            .putInt(1)
            .array()
        val body1 = ByteArray(500) { 0x2A } // 12 + 500 = 512 (exact maxPacketSizeIn)
        val body2 = ByteArray(100) { 0x3B } // short packet -> ends DATA container
        val respBytes = UsbPtpChannel.encodeContainer(PtpContainerType.RESPONSE, PtpResponseCode.OK, 1)
        val reads = ArrayDeque<ByteArray>().apply {
            add(header + body1)
            add(body2)
            add(respBytes)
        }
        val fake = object : UsbBulkTransport {
            override val maxPacketSizeIn = 512
            override val maxPacketSizeOut = 512
            override fun bulkWrite(data: ByteArray, timeoutMs: Int) {}
            override fun bulkRead(buffer: ByteArray, timeoutMs: Int): Int {
                val next = reads.removeFirstOrNull() ?: return 0
                System.arraycopy(next, 0, buffer, 0, next.size)
                return next.size
            }
            override fun close() {}
        }
        val resp = UsbPtpChannel(fake).execute(PtpOpCode.GET_OBJECT, intArrayOf(PtpOpCode.SONY_LIVEVIEW_OBJECT_HANDLE))
        assertEquals(PtpResponseCode.OK, resp.code)
        assertEquals(600, resp.data.size)
        assertEquals(0x2A, resp.data[0].toInt())
        assertEquals(0x3B, resp.data[599].toInt())
    }

    @Test
    fun channelSkipsInterleavedEventAndUsesTxIdZeroForOpenSession() {
        val writtenTxIds = mutableListOf<Int>()
        val openResp = UsbPtpChannel.encodeContainer(PtpContainerType.RESPONSE, PtpResponseCode.OK, 0)
        val eventPkt = UsbPtpChannel.encodeContainer(PtpContainerType.EVENT, 0x4006, 0)
        val infoResp = UsbPtpChannel.encodeContainer(PtpContainerType.RESPONSE, PtpResponseCode.OK, 1)
        val reads = ArrayDeque<ByteArray>().apply {
            add(openResp)
            add(eventPkt)
            add(infoResp)
        }
        val fake = object : UsbBulkTransport {
            override val maxPacketSizeIn = 512
            override val maxPacketSizeOut = 512
            override fun bulkWrite(data: ByteArray, timeoutMs: Int) {
                val txId = ByteBuffer.wrap(data).order(ByteOrder.LITTLE_ENDIAN).getInt(8)
                writtenTxIds.add(txId)
            }
            override fun bulkRead(buffer: ByteArray, timeoutMs: Int): Int {
                val next = reads.removeFirstOrNull() ?: return 0
                System.arraycopy(next, 0, buffer, 0, next.size)
                return next.size
            }
            override fun close() {}
        }
        val ch = UsbPtpChannel(fake)
        assertEquals(PtpResponseCode.OK, ch.execute(PtpOpCode.OPEN_SESSION, intArrayOf(1)).code)
        assertEquals(PtpResponseCode.OK, ch.execute(PtpOpCode.GET_DEVICE_INFO).code)
        assertEquals(listOf(0, 1), writtenTxIds)
    }

    @Test
    fun cancellationDoesNotCallRecoverPipe() {
        var recoverCalls = 0
        val fake = object : UsbBulkTransport {
            override val maxPacketSizeIn = 512
            override val maxPacketSizeOut = 512
            override fun bulkWrite(data: ByteArray, timeoutMs: Int) {}
            override fun bulkRead(buffer: ByteArray, timeoutMs: Int): Int {
                throw CancellationException("cancelled")
            }
            override fun recoverPipe() {
                recoverCalls++
            }
            override fun close() {}
        }
        assertFailsWith<CancellationException> {
            UsbPtpChannel(fake).execute(PtpOpCode.GET_DEVICE_INFO)
        }
        assertEquals(0, recoverCalls)
    }

    @Test
    fun parse9209LegacySingleArrayAndStepSupport() {
        val buf = ByteBuffer.allocate(96).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(2L)
        // Prop 1: WHITE_BALANCE (single enum array on 0xC8)
        buf.putShort(SonyPropertyCode.WHITE_BALANCE.toShort())
        buf.putShort(0x0004)
        buf.put(0x01)
        buf.put(0x01)
        buf.putShort(0x0002)
        buf.putShort(0x0002)
        buf.put(0x02)
        buf.putShort(2)
        buf.putShort(0x0002)
        buf.putShort(0x0004)
        // Prop 2: ISO (formFlag=0x00, step-only exposure control on 0xC8)
        buf.putShort(SonyPropertyCode.ISO.toShort())
        buf.putShort(0x0006)
        buf.put(0x00)
        buf.put(0x01)
        buf.putInt(100)
        buf.putInt(800)
        buf.put(0x00)

        val parsed = SonyDeviceProperty.parseAllFrom9209(buf.array().copyOf(buf.position()), dualEnumArrays = false)
        assertEquals(2, parsed.size)
        val iso = parsed[SonyPropertyCode.ISO]
        assertNotNull(iso)
        assertEquals(0, iso.formFlag)
        assertTrue(iso.supportsStepControl)
        assertTrue(iso.isInteractive)
        assertFalse(parsed[SonyPropertyCode.WHITE_BALANCE]!!.supportsStepControl)
    }
}
