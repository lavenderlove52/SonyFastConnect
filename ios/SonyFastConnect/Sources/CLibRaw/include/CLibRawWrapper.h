#ifndef SFC_CLIBRAW_WRAPPER_H
#define SFC_CLIBRAW_WRAPPER_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    /// Heap-allocated RGBA16 buffer (width * height * 4 * sizeof(uint16_t)), host endian.
    /// Free via `sfc_libraw_free_result`.
    uint16_t *rgba16_data;
    size_t byte_count;
    int32_t width;
    int32_t height;
    int32_t full_width;
    int32_t full_height;
    char camera_make[64];
    char camera_model[64];
    char lens_model[128];
    float iso;
    float shutter_sec;
    float aperture;
    float focal_length_mm;
    int32_t error_code;
    char error_message[256];
} SFCRawDecodeResult;

/// Decodes a RAW image file (Sony ARW including ILCE-7M5 & ILCE-6400, DNG, etc.)
/// into a 16-bit linear Display P3 (DCI-P3 D65) RGBA16 pixel buffer suitable for
/// CoreImage (`CIFormat.RGBA16`, `CGColorSpace.linearDisplayP3`).
///
/// @param path Absolute UTF-8 file path to the RAW file.
/// @param half_size Non-zero to decode at half-size (~0.35s for 33MP preview); 0 for full sensor resolution.
SFCRawDecodeResult sfc_libraw_decode_file(const char *path, int32_t half_size);

/// Releases pixel memory owned by `SFCRawDecodeResult`.
void sfc_libraw_free_result(SFCRawDecodeResult *result);

#ifdef __cplusplus
}
#endif

#endif /* SFC_CLIBRAW_WRAPPER_H */
