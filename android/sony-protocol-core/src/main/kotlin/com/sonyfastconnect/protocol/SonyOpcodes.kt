package com.sonyfastconnect.protocol

/**
 * Standard PTP (ISO 15740) and Sony SDIO USB PC Remote operation codes.
 * Compatible with Sony α6400 (ILCE-6400) and A7M5 (ILCE-7M5) in "PC Remote" USB mode.
 */
object PtpOpCode {
    const val GET_DEVICE_INFO = 0x1001
    const val OPEN_SESSION = 0x1002
    const val CLOSE_SESSION = 0x1003
    const val GET_STORAGE_IDS = 0x1004
    const val GET_OBJECT_HANDLES = 0x1007
    const val GET_OBJECT_INFO = 0x1008
    const val GET_OBJECT = 0x1009
    const val GET_THUMB = 0x100A
    const val GET_PARTIAL_OBJECT = 0x101B

    // Sony SDIO PC Remote extensions
    const val SONY_SDIO_CONNECT = 0x9201
    const val SONY_SDIO_GET_EXT_DEV_INFO = 0x9202
    const val SONY_SET_EXT_DEVICE_PROP = 0x9205
    const val SONY_SDIO_CONTROL_DEVICE = 0x9207
    const val SONY_GET_ALL_EXT_PROPS = 0x9209

    // Special object handles for USB PC Remote:
    // 0xFFFFC001 = captured still photo waiting in camera RAM buffer (must be drained or camera blocks REC)
    // 0xFFFFC002 = LiveView JPEG stream
    const val SONY_CAPTURE_OBJECT_HANDLE = 0xFFFFC001.toInt()
    const val SONY_LIVEVIEW_OBJECT_HANDLE = 0xFFFFC002.toInt()
}

object PtpContainerType {
    const val COMMAND = 0x0001
    const val DATA = 0x0002
    const val RESPONSE = 0x0003
    const val EVENT = 0x0004
}

object PtpResponseCode {
    const val OK = 0x2001
    const val GENERAL_ERROR = 0x2002
    const val SESSION_NOT_OPEN = 0x2003
    const val INVALID_TRANSACTION = 0x2004
    const val OP_NOT_SUPPORTED = 0x2005
    const val PARAMETER_NOT_SUPPORTED = 0x2006
    const val INVALID_OBJECT_HANDLE = 0x2009
    const val DEVICE_BUSY = 0x2019
    const val SESSION_ALREADY_OPEN = 0x201E
}

object SonyControlCode {
    const val SHUTTER_S1_HALF_PRESS = 0xD2C1
    const val SHUTTER_S2_FULL_PRESS = 0xD2C2
    const val MOVIE_RECORD = 0xD2C8
    const val MANUAL_FOCUS_STEP = 0xD2D1
    const val AF_AREA_POSITION = 0xD2DC
    const val REMOTE_TOUCH = 0xD2E4
    const val REMOTE_TOUCH_CANCEL = 0xD2E5
}

class UsbPtpException(
    message: String,
    val responseCode: Int? = null,
    cause: Throwable? = null,
    val isIoError: Boolean = false
) : Exception(message, cause)
