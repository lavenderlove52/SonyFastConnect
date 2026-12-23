package com.sonyfastconnect.android.monitor

import android.content.Context
import com.sonyfastconnect.protocol.SonyDeviceProperty
import com.sonyfastconnect.protocol.SonyPropertyCode
import org.json.JSONArray
import org.json.JSONObject
import kotlin.math.abs

/**
 * One-tap camera preference profile: batch-applies supported exposure, focus, WB, PP,
 * and monitor assist settings to the connected Sony camera in a single tap.
 */
data class CameraScenePreset(
    val id: String,
    val name: String,
    val summary: String,
    val propertyTargets: Map<Int, Long>,
    val monitorLook: BuiltInFilmLook? = null,
    val enableZebra: Boolean? = null,
    val enablePeaking: Boolean? = null,
    val enableHistogram: Boolean? = null,
    val isCustom: Boolean = false
)

object BuiltInCameraPresets {
    val all: List<CameraScenePreset> = listOf(
        CameraScenePreset(
            id = "preset-car-day",
            name = "车拍行车（白天）",
            summary = "F5.6 · EV -0.7 · 日光 · AF-S · PP10(HLG2) · 斑马+直方图",
            propertyTargets = mapOf(
                SonyPropertyCode.F_NUMBER to 560L,
                SonyPropertyCode.EXPOSURE_BIAS to (-700L),
                SonyPropertyCode.WHITE_BALANCE to 0x0004L, // Daylight
                SonyPropertyCode.FOCUS_MODE to 0x0002L,    // AF-S (tap road then lock MF)
                SonyPropertyCode.PICTURE_PROFILE to 10L    // PP10 (HLG2)
            ),
            monitorLook = BuiltInFilmLook.NONE,
            enableZebra = true,
            enableHistogram = true
        ),
        CameraScenePreset(
            id = "preset-street-day",
            name = "白天扫街",
            summary = "F2.8 · EV -0.3 · AWB · AF-C · 跟踪点M · 连拍Mid · FL2",
            propertyTargets = mapOf(
                SonyPropertyCode.F_NUMBER to 280L,
                SonyPropertyCode.EXPOSURE_BIAS to (-300L),
                SonyPropertyCode.WHITE_BALANCE to 0x0002L, // AWB
                SonyPropertyCode.FOCUS_MODE to 0x8004L,    // AF-C
                SonyPropertyCode.FOCUS_AREA to 0x0205L,    // Tracking Spot M
                SonyPropertyCode.DRIVE_MODE to 0x0001_0003L, // Cont Mid
                SonyPropertyCode.PICTURE_PROFILE to 0L
            ),
            monitorLook = BuiltInFilmLook.FL2,
            enableZebra = false,
            enableHistogram = true
        ),
        CameraScenePreset(
            id = "preset-portrait",
            name = "人像奶油虚化",
            summary = "最大光圈 · EV +0.3 · 日光 · AF-C广域 · Portra 400",
            propertyTargets = mapOf(
                SonyPropertyCode.F_NUMBER to 140L,         // Picks widest aperture of attached lens
                SonyPropertyCode.EXPOSURE_BIAS to 300L,
                SonyPropertyCode.WHITE_BALANCE to 0x0004L,
                SonyPropertyCode.FOCUS_MODE to 0x8004L,
                SonyPropertyCode.FOCUS_AREA to 0x0001L,    // Wide
                SonyPropertyCode.PICTURE_PROFILE to 0L
            ),
            monitorLook = BuiltInFilmLook.PORTRA_400,
            enableZebra = false,
            enableHistogram = true
        ),
        CameraScenePreset(
            id = "preset-night-neon",
            name = "夜景街头霓虹",
            summary = "最大光圈 · 1/60s · EV -0.7 · AF-S · CineStill 800T",
            propertyTargets = mapOf(
                SonyPropertyCode.F_NUMBER to 140L,
                SonyPropertyCode.SHUTTER_SPEED to ((1L shl 16) or 60L),
                SonyPropertyCode.EXPOSURE_BIAS to (-700L),
                SonyPropertyCode.FOCUS_MODE to 0x0002L,
                SonyPropertyCode.PICTURE_PROFILE to 0L
            ),
            monitorLook = BuiltInFilmLook.CINESTILL_800T,
            enableZebra = false,
            enableHistogram = true
        ),
        CameraScenePreset(
            id = "preset-landscape",
            name = "旅行风光",
            summary = "F8 · ISO 100 · 日光 · AF-S · Fuji Provia",
            propertyTargets = mapOf(
                SonyPropertyCode.F_NUMBER to 800L,
                SonyPropertyCode.ISO to 100L,
                SonyPropertyCode.WHITE_BALANCE to 0x0004L,
                SonyPropertyCode.FOCUS_MODE to 0x0002L,
                SonyPropertyCode.PICTURE_PROFILE to 0L
            ),
            monitorLook = BuiltInFilmLook.FUJI_PROVIA,
            enableZebra = true,
            enableHistogram = true
        ),
        CameraScenePreset(
            id = "preset-vlog",
            name = "手持 Vlog 视频",
            summary = "1/60s · F2.8 · 日光 · AF-C · PP10 · 斑马+峰值",
            propertyTargets = mapOf(
                SonyPropertyCode.SHUTTER_SPEED to ((1L shl 16) or 60L),
                SonyPropertyCode.F_NUMBER to 280L,
                SonyPropertyCode.WHITE_BALANCE to 0x0004L,
                SonyPropertyCode.FOCUS_MODE to 0x8004L,
                SonyPropertyCode.PICTURE_PROFILE to 10L
            ),
            monitorLook = BuiltInFilmLook.FL3,
            enableZebra = true,
            enablePeaking = true,
            enableHistogram = true
        )
    )

    /**
     * Finds the exact or closest valid settable value for [prop] so a preset asking for F1.4
     * gracefully selects F3.5 on the 18-135 lens instead of failing.
     */
    fun nearestSettableValue(prop: SonyDeviceProperty, target: Long): Long? {
        val values = prop.settableValues
        if (values.isEmpty()) return null
        if (target in values) return target

        // Discrete enum properties (WB, FocusMode, FocusArea, DriveMode, PP) require exact match.
        val numericCodes = setOf(
            SonyPropertyCode.F_NUMBER,
            SonyPropertyCode.EXPOSURE_BIAS,
            SonyPropertyCode.ISO
        )
        if (prop.code !in numericCodes) return null

        return values.minByOrNull { abs(it - target) }
    }
}

/** Persistent store for user-saved custom camera preference presets. */
class AndroidPresetStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("sfc_camera_presets", Context.MODE_PRIVATE)

    fun loadCustomPresets(): List<CameraScenePreset> {
        val raw = prefs.getString("custom_presets_json", null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            List(arr.length()) { i ->
                val obj = arr.getJSONObject(i)
                val propsObj = obj.optJSONObject("props")
                val map = LinkedHashMap<Int, Long>()
                if (propsObj != null) {
                    val keys = propsObj.keys()
                    while (keys.hasNext()) {
                        val k = keys.next()
                        k.toIntOrNull()?.let { code -> map[code] = propsObj.getLong(k) }
                    }
                }
                val lookName = obj.optString("look", "")
                val look = BuiltInFilmLook.entries.firstOrNull { it.name == lookName }
                CameraScenePreset(
                    id = obj.getString("id"),
                    name = obj.getString("name"),
                    summary = obj.optString("summary", ""),
                    propertyTargets = map,
                    monitorLook = look,
                    enableZebra = if (obj.has("zebra")) obj.getBoolean("zebra") else null,
                    enablePeaking = if (obj.has("peaking")) obj.getBoolean("peaking") else null,
                    enableHistogram = if (obj.has("hist")) obj.getBoolean("hist") else null,
                    isCustom = true
                )
            }
        }.getOrDefault(emptyList())
    }

    fun saveCustomPresets(list: List<CameraScenePreset>) {
        val arr = JSONArray()
        for (p in list) {
            val obj = JSONObject().apply {
                put("id", p.id)
                put("name", p.name)
                put("summary", p.summary)
                val propsObj = JSONObject()
                for ((k, v) in p.propertyTargets) propsObj.put(k.toString(), v)
                put("props", propsObj)
                p.monitorLook?.let { put("look", it.name) }
                p.enableZebra?.let { put("zebra", it) }
                p.enablePeaking?.let { put("peaking", it) }
                p.enableHistogram?.let { put("hist", it) }
            }
            arr.put(obj)
        }
        prefs.edit().putString("custom_presets_json", arr.toString()).apply()
    }
}
