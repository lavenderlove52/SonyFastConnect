package com.sonyfastconnect.protocol

import java.io.ByteArrayOutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CancellationException

/**
 * Low-level USB bulk transport abstraction so `sony-protocol-core` stays pure Kotlin & unit-testable.
 * On Android, implemented via `UsbDeviceConnection.bulkTransfer` in `app`.
 */
interface UsbBulkTransport {
    val maxPacketSizeIn: Int
    val maxPacketSizeOut: Int

    /** Writes all [data] bytes to the Bulk-Out endpoint. */
    fun bulkWrite(data: ByteArray, timeoutMs: Int = 5000)

    /** Reads up to [buffer.size] bytes from the Bulk-In endpoint; returns actual byte count read (0 for ZLP). */
    fun bulkRead(buffer: ByteArray, timeoutMs: Int = 5000): Int

    /** Clears endpoint halt/stall and drains any stale Bulk-In bytes after a failed transaction. */
    fun recoverPipe() {}

    fun close()
}

data class UsbPtpResponse(
    val code: Int,
    val transactionId: Int,
    val parameters: IntArray,
    val data: ByteArray
)

/**
 * USB Still Image Capture Class (ISO 15740) 12-byte container codec and transaction runner.
 * Handles Bulk-In ZLPs, coalesced containers, and transaction ID validation cleanly.
 */
class UsbPtpChannel(private val transport: UsbBulkTransport) {
    private var nextTransactionId: Int = 1
    private var leftover: ByteArray = ByteArray(0)
    private var leftoverOffset: Int = 0
    private val readScratch: ByteArray = ByteArray(maxOf(16 * 1024, transport.maxPacketSizeIn * 16))

    fun execute(
        opCode: Int,
        parameters: IntArray = IntArray(0),
        dataOut: ByteArray? = null,
        timeoutMs: Int = 5000
    ): UsbPtpResponse {
        // ISO 15740: OpenSession uses TransactionID 0 and resets subsequent transaction numbering to 1.
        val txId = if (opCode == PtpOpCode.OPEN_SESSION) {
            nextTransactionId = 1
            0
        } else {
            val id = nextTransactionId++
            if (nextTransactionId == 0 || nextTransactionId == -1) nextTransactionId = 1
            id
        }
        try {
            val cmdPacket = encodeContainer(
                type = PtpContainerType.COMMAND,
                code = opCode,
                transactionId = txId,
                parameters = parameters
            )
            transport.bulkWrite(cmdPacket, timeoutMs)

            if (dataOut != null) {
                val dataPacket = encodeDataContainer(
                    code = opCode,
                    transactionId = txId,
                    payload = dataOut
                )
                transport.bulkWrite(dataPacket, timeoutMs)
                // USB Bulk-Out ZLP rule when total transfer is an exact multiple of maxPacketSizeOut
                if (transport.maxPacketSizeOut > 0 && dataPacket.size % transport.maxPacketSizeOut == 0) {
                    transport.bulkWrite(ByteArray(0), timeoutMs)
                }
            }

            // Read Data (optional) followed by Response container; ignore any interleaved EVENT containers.
            var receivedData = ByteArray(0)
            var eventSkips = 0
            while (true) {
                val container = readContainer(timeoutMs)
                if (container.type == PtpContainerType.EVENT && eventSkips < 8) {
                    eventSkips++
                    continue
                }
                if (container.transactionId != txId && container.transactionId != 0) {
                    throw UsbPtpException(
                        "USB-PTP transaction mismatch: expected $txId, got ${container.transactionId} (op=0x${opCode.toString(16)})"
                    )
                }
                when (container.type) {
                    PtpContainerType.DATA -> {
                        receivedData = container.payload
                    }
                    PtpContainerType.RESPONSE -> {
                        val respParams = decodeIntParams(container.payload)
                        return UsbPtpResponse(
                            code = container.code,
                            transactionId = container.transactionId,
                            parameters = respParams,
                            data = receivedData
                        )
                    }
                    else -> {
                        throw UsbPtpException(
                            "Unexpected USB-PTP container type 0x${container.type.toString(16)} for op 0x${opCode.toString(16)}"
                        )
                    }
                }
            }
        } catch (ce: CancellationException) {
            // Never send CLEAR_FEATURE(ENDPOINT_HALT) on coroutine cancellation — resetting DATA0/DATA1
            // toggle on a non-halted endpoint breaks subsequent Bulk-Out transfers on Sony α6400.
            leftover = ByteArray(0)
            leftoverOffset = 0
            throw ce
        } catch (e: Throwable) {
            leftover = ByteArray(0)
            leftoverOffset = 0
            // Only send CLEAR_FEATURE(ENDPOINT_HALT) on genuine USB I/O transport errors (stall/timeout).
            if (e is UsbPtpException && e.isIoError) {
                runCatching { transport.recoverPipe() }
            }
            if (e is UsbPtpException) {
                if (e.message?.contains("op=0x") == true) throw e
                throw UsbPtpException(
                    "${e.message} (op=0x${opCode.toString(16)})",
                    e.responseCode,
                    e,
                    e.isIoError
                )
            }
            throw e
        }
    }

    private data class RawContainer(
        val type: Int,
        val code: Int,
        val transactionId: Int,
        val payload: ByteArray
    )

    private fun readContainer(timeoutMs: Int): RawContainer {
        val chunk = readScratch

        // Assemble first packet (either from leftover bytes or Bulk-In, skipping Bulk-In ZLPs).
        val firstBuf: ByteArray
        val firstStart: Int
        val firstCount: Int
        if (leftoverOffset < leftover.size) {
            firstBuf = leftover
            firstStart = leftoverOffset
            firstCount = leftover.size - leftoverOffset
            leftover = ByteArray(0)
            leftoverOffset = 0
        } else {
            var n = 0
            var zlpRetries = 0
            while (zlpRetries < 4) {
                n = transport.bulkRead(chunk, timeoutMs)
                if (n > 0) break
                zlpRetries++
            }
            if (n <= 0) {
                throw UsbPtpException("USB-PTP Bulk-In returned empty/ZLP ($zlpRetries retries)")
            }
            firstBuf = chunk
            firstStart = 0
            firstCount = n
        }

        // Ensure we have at least 12 bytes for the USB-PTP container header.
        val headerBytes = ByteArray(12)
        var have = minOf(firstCount, 12)
        System.arraycopy(firstBuf, firstStart, headerBytes, 0, have)
        var extraStart = firstStart + have
        var extraCount = firstCount - have
        var extraBuf = firstBuf

        while (have < 12) {
            val n = transport.bulkRead(chunk, timeoutMs)
            if (n <= 0) {
                throw UsbPtpException("USB-PTP header truncated ($have/12 bytes)")
            }
            val need = 12 - have
            val take = minOf(n, need)
            System.arraycopy(chunk, 0, headerBytes, have, take)
            have += take
            if (n > take) {
                extraBuf = chunk
                extraStart = take
                extraCount = n - take
            }
        }

        val header = ByteBuffer.wrap(headerBytes).order(ByteOrder.LITTLE_ENDIAN)
        val totalLength = header.int
        val type = header.short.toInt() and 0xFFFF
        val code = header.short.toInt() and 0xFFFF
        val txId = header.int

        // ISO 15740 Section 7.1.1: totalLength == 0xFFFFFFFF (-1) means unknown/streaming length;
        // read Bulk-In packets until a short packet (< maxPacketSizeIn) or ZLP (0 bytes).
        if (totalLength == -1) {
            val maxPkt = transport.maxPacketSizeIn.coerceAtLeast(64)
            val out = ByteArrayOutputStream(64 * 1024)
            if (extraCount > 0) {
                out.write(extraBuf, extraStart, extraCount)
            }
            var transferDone = (firstCount % maxPkt != 0)
            while (!transferDone) {
                val n = transport.bulkRead(chunk, timeoutMs)
                if (n <= 0) break
                out.write(chunk, 0, n)
                if (n % maxPkt != 0) break
            }
            return RawContainer(type = type, code = code, transactionId = txId, payload = out.toByteArray())
        }

        if (totalLength < 12 || totalLength > 256 * 1024 * 1024) {
            throw UsbPtpException("Invalid USB-PTP container length: $totalLength")
        }

        val payloadLen = totalLength - 12
        val out = ByteArrayOutputStream(payloadLen)

        if (extraCount > 0) {
            val toCopy = minOf(extraCount, payloadLen)
            if (toCopy > 0) {
                out.write(extraBuf, extraStart, toCopy)
            }
            if (extraCount > toCopy) {
                // Preserve coalesced trailing bytes for the next container.
                leftover = extraBuf.copyOfRange(extraStart + toCopy, extraStart + extraCount)
                leftoverOffset = 0
            }
        }

        var remaining = payloadLen - out.size()
        while (remaining > 0) {
            val n = transport.bulkRead(chunk, timeoutMs)
            if (n <= 0) {
                throw UsbPtpException("USB-PTP bulkRead ended prematurely ($remaining bytes remaining)")
            }
            val toCopy = minOf(n, remaining)
            out.write(chunk, 0, toCopy)
            remaining -= toCopy
            if (n > toCopy) {
                leftover = chunk.copyOfRange(toCopy, n)
                leftoverOffset = 0
            }
        }

        return RawContainer(type = type, code = code, transactionId = txId, payload = out.toByteArray())
    }

    companion object {
        fun encodeContainer(
            type: Int,
            code: Int,
            transactionId: Int,
            parameters: IntArray = IntArray(0)
        ): ByteArray {
            val totalLen = 12 + parameters.size * 4
            val buf = ByteBuffer.allocate(totalLen).order(ByteOrder.LITTLE_ENDIAN)
            buf.putInt(totalLen)
            buf.putShort(type.toShort())
            buf.putShort(code.toShort())
            buf.putInt(transactionId)
            for (p in parameters) {
                buf.putInt(p)
            }
            return buf.array()
        }

        fun encodeDataContainer(code: Int, transactionId: Int, payload: ByteArray): ByteArray {
            val totalLen = 12 + payload.size
            val buf = ByteBuffer.allocate(totalLen).order(ByteOrder.LITTLE_ENDIAN)
            buf.putInt(totalLen)
            buf.putShort(PtpContainerType.DATA.toShort())
            buf.putShort(code.toShort())
            buf.putInt(transactionId)
            buf.put(payload)
            return buf.array()
        }

        private fun decodeIntParams(bytes: ByteArray): IntArray {
            val count = bytes.size / 4
            if (count == 0) return IntArray(0)
            val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            return IntArray(count) { buf.int }
        }
    }
}
