#include "include/CLibRawWrapper.h"
#include "libraw/libraw.h"

#include <cstdlib>
#include <cstring>
#include <cstdio>
#include <memory>

static void copy_cstr(char *dst, size_t dst_size, const char *src) {
    if (!dst || dst_size == 0) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    std::snprintf(dst, dst_size, "%s", src);
}

extern "C" SFCRawDecodeResult sfc_libraw_decode_file(const char *path, int32_t half_size) {
    SFCRawDecodeResult out;
    std::memset(&out, 0, sizeof(out));

    if (!path || path[0] == '\0') {
        out.error_code = -1;
        copy_cstr(out.error_message, sizeof(out.error_message), "Empty RAW file path");
        return out;
    }

    // Heap-allocate LibRaw (~200KB+) to avoid overflowing Swift Concurrency / iOS worker thread stacks (512KB)
    auto processor = std::make_unique<LibRaw>();
    // Configure for 16-bit linear Display P3 (DCI-P3 D65) output with camera WB & highlight blend
    processor->imgdata.params.use_camera_wb = 1;
    processor->imgdata.params.use_auto_wb = 0;
    processor->imgdata.params.output_color = 7;   // DCI-P3 D65 == Apple Display P3 primaries
    processor->imgdata.params.output_bps = 16;    // Full 16-bit precision for 14-bit RAW headroom
    processor->imgdata.params.gamm[0] = 1.0;      // Pure linear gamma (matches CGColorSpace.linearDisplayP3)
    processor->imgdata.params.gamm[1] = 1.0;
    processor->imgdata.params.no_auto_bright = 1; // Preserve true highlight headroom without auto-clip
    processor->imgdata.params.highlight = 2;      // Blend highlights smoothly
    processor->imgdata.params.half_size = half_size ? 1 : 0;
    processor->imgdata.params.user_qual = half_size ? 0 : 3; // Fast for preview, AHD for full-res export

    int rc = processor->open_file(path);
    if (rc != LIBRAW_SUCCESS) {
        out.error_code = rc;
        copy_cstr(out.error_message, sizeof(out.error_message), libraw_strerror(rc));
        return out;
    }

    // Record camera & EXIF metadata
    copy_cstr(out.camera_make, sizeof(out.camera_make), processor->imgdata.idata.make);
    copy_cstr(out.camera_model, sizeof(out.camera_model), processor->imgdata.idata.model);
    copy_cstr(out.lens_model, sizeof(out.lens_model), processor->imgdata.lens.Lens);
    out.full_width = processor->imgdata.sizes.iwidth;
    out.full_height = processor->imgdata.sizes.iheight;
    out.iso = processor->imgdata.other.iso_speed;
    out.shutter_sec = processor->imgdata.other.shutter;
    out.aperture = processor->imgdata.other.aperture;
    out.focal_length_mm = processor->imgdata.other.focal_len;

    rc = processor->unpack();
    if (rc != LIBRAW_SUCCESS) {
        out.error_code = rc;
        copy_cstr(out.error_message, sizeof(out.error_message), libraw_strerror(rc));
        processor->recycle();
        return out;
    }

    rc = processor->dcraw_process();
    if (rc != LIBRAW_SUCCESS) {
        out.error_code = rc;
        copy_cstr(out.error_message, sizeof(out.error_message), libraw_strerror(rc));
        processor->recycle();
        return out;
    }

    int mem_err = 0;
    libraw_processed_image_t *img = processor->dcraw_make_mem_image(&mem_err);
    if (!img || mem_err != LIBRAW_SUCCESS) {
        out.error_code = mem_err != 0 ? mem_err : -2;
        copy_cstr(out.error_message, sizeof(out.error_message),
                  mem_err != 0 ? libraw_strerror(mem_err) : "dcraw_make_mem_image failed");
        processor->recycle();
        return out;
    }

    if (img->type != LIBRAW_IMAGE_BITMAP || img->colors != 3 || img->bits != 16) {
        out.error_code = -3;
        copy_cstr(out.error_message, sizeof(out.error_message), "Unexpected LibRaw output format");
        LibRaw::dcraw_clear_mem(img);
        processor->recycle();
        return out;
    }

    // Free LibRaw's full internal sensor buffer (~260–480 MB) BEFORE allocating rgba16_data!
    processor->recycle();

    const size_t pixel_count = static_cast<size_t>(img->width) * static_cast<size_t>(img->height);
    const size_t rgba_bytes = pixel_count * 4 * sizeof(uint16_t);
    uint16_t *rgba = static_cast<uint16_t *>(std::malloc(rgba_bytes));
    if (!rgba) {
        out.error_code = -4;
        copy_cstr(out.error_message, sizeof(out.error_message), "Out of memory allocating RGBA16 buffer");
        LibRaw::dcraw_clear_mem(img);
        return out;
    }

    // Expand RGB16 -> RGBA16 (alpha = 65535) for zero-copy CoreImage CIFormat.RGBA16 ingestion
    const uint16_t *src = reinterpret_cast<const uint16_t *>(img->data);
    uint16_t *dst = rgba;
    for (size_t i = 0; i < pixel_count; ++i) {
        dst[0] = src[0];
        dst[1] = src[1];
        dst[2] = src[2];
        dst[3] = 0xFFFF;
        src += 3;
        dst += 4;
    }

    out.rgba16_data = rgba;
    out.byte_count = rgba_bytes;
    out.width = img->width;
    out.height = img->height;
    out.error_code = 0;

    LibRaw::dcraw_clear_mem(img);
    return out;
}

extern "C" void sfc_libraw_free_result(SFCRawDecodeResult *result) {
    if (!result) return;
    if (result->rgba16_data) {
        std::free(result->rgba16_data);
        result->rgba16_data = nullptr;
    }
    result->byte_count = 0;
}
